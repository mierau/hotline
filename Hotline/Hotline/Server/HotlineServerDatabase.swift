#if os(macOS)
import Foundation
import SQLite3

/// Everything a server keeps that grows: accounts, bans, its activity, what's happened on it, its
/// statistics, how busy it's been, and its message board and news.
/// One SQLite file, written ahead (WAL), and moved forward a version at a time with
/// `user_version`.
public actor HotlineServerDatabase {
  /// Its own queue, which SQLite's work waits on the disk in, apart from everyone else's.
  nonisolated let queue = DispatchSerialQueue(label: "Hotline Server Database", qos: .utility)
  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    self.queue.asUnownedSerialExecutor()
  }

  public enum Failure: Error, Equatable {
    case sqlite(code: Int32, message: String)
    /// There's already an account with that login.
    case accountExists(String)
    /// There's no account with that login.
    case noSuchAccount(String)
    /// It was moved on to a version a newer Hotline made, which this one doesn't know.
    case newerVersion(Int32)
    /// There's already something in the news by that name, there.
    case newsItemExists
    /// There's no such bundle or category in the news.
    case noSuchNewsItem
    /// The news has as much as a server keeps, there or in all.
    case newsFull
    /// A bundle can't go into itself, or into what's in it.
    case newsMoveInside
    /// What's in it would go deeper than news goes.
    case newsTooDeep
  }

  /// The version the tables are at, as `user_version`.
  static let currentVersion: Int32 = 10

  private var db: OpaquePointer?
  private var statements: [String: OpaquePointer] = [:]
  /// What's happened, waiting to be written, which `writeActivity()` writes.
  nonisolated let activity: HotlineServerActivityLog
  /// How busy it's been, counted and waiting to be written, which `writeStatistics()` writes.
  nonisolated let statistics = HotlineServerCounter()
  /// Counted up as the board changes, and as the news does, so what's made from them can be kept
  /// until they change, wherever they're changed from.
  public internal(set) var boardVersion = 0
  public internal(set) var newsVersion = 0

  /// Opens the database at `url`, making it if needed, or one in memory when `url` is nil.
  public init(url: URL?) throws {
    var handle: OpaquePointer?
    let path = url?.path(percentEncoded: false) ?? ":memory:"
    if let url {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
      let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Couldn't open the database."
      sqlite3_close(handle)
      throw Failure.sqlite(code: SQLITE_CANTOPEN, message: message)
    }
    self.db = handle
    do {
      try Self.execute("PRAGMA journal_mode = WAL", on: handle)
      try Self.execute("PRAGMA foreign_keys = ON", on: handle)
      try Self.migrate(handle)
      self.activity = HotlineServerActivityLog(after: try Self.select("SELECT MAX(id) FROM activity", on: handle) { $0.int64(0) }.first ?? 0)
    } catch {
      sqlite3_close(handle)
      self.db = nil
      throw error
    }
  }

  deinit {
    for statement in self.statements.values {
      sqlite3_finalize(statement)
    }
    if let db = self.db {
      sqlite3_close(db)
    }
  }

  // MARK: - Accounts

  public func accounts() throws -> [HotlineServerAccount] {
    try self.rows("SELECT login, name, access, password_salt, password_hash, password_iterations FROM accounts ORDER BY name COLLATE NOCASE, login_key") { row in
      Self.account(from: row)
    }
  }

  /// The account whose login is `login`, however it's typed, as `HotlineServerAccount.key(for:)`
  /// has it.
  public func account(login: String) throws -> HotlineServerAccount? {
    try self.rows("SELECT login, name, access, password_salt, password_hash, password_iterations FROM accounts WHERE login_key = ?1", [.text(HotlineServerAccount.key(for: login))]) { row in
      Self.account(from: row)
    }.first
  }

  public func countAccounts() throws -> Int {
    try self.rows("SELECT COUNT(*) FROM accounts") { $0.int(0) }.first ?? 0
  }

  /// Adds an account, or throws `accountExists` if its login is taken, however it's typed.
  public func insert(_ account: HotlineServerAccount) throws {
    guard try self.account(login: account.login) == nil else {
      throw Failure.accountExists(account.login)
    }
    try self.run("INSERT INTO accounts (login_key, login, name, access, password_salt, password_hash, password_iterations, created) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                 Self.values(for: account) + [.double(Date.now.timeIntervalSince1970)])
  }

  /// Saves changes to the account that had `login`, which can include a new login, as long as no
  /// other account has it.
  public func update(_ account: HotlineServerAccount, login: String) throws {
    guard try self.account(login: login) != nil else {
      throw Failure.noSuchAccount(login)
    }
    if account.id != HotlineServerAccount.key(for: login), try self.account(login: account.login) != nil {
      throw Failure.accountExists(account.login)
    }
    try self.run("UPDATE accounts SET login_key = ?1, login = ?2, name = ?3, access = ?4, password_salt = ?5, password_hash = ?6, password_iterations = ?7 WHERE login_key = ?8",
                 Self.values(for: account) + [.text(HotlineServerAccount.key(for: login))])
  }

  public func deleteAccount(login: String) throws {
    guard try self.account(login: login) != nil else {
      throw Failure.noSuchAccount(login)
    }
    try self.run("DELETE FROM accounts WHERE login_key = ?1", [.text(HotlineServerAccount.key(for: login))])
  }

  /// A change to the accounts, as several are made at once.
  public enum AccountChange: Sendable {
    case insert(HotlineServerAccount)
    /// The account that had `login`, as it is now.
    case update(HotlineServerAccount, login: String)
    case delete(login: String)
  }

  /// Makes several changes to the accounts, one after another, as one: all of them, or, if any
  /// can't be made, none.
  public func apply(_ changes: [AccountChange]) throws {
    // Closed, nothing's saved, which isn't to pass for having saved it.
    guard self.db != nil else {
      throw Failure.sqlite(code: SQLITE_MISUSE, message: "The database is closed.")
    }
    try self.transaction {
      for change in changes {
        switch change {
        case .insert(let account):
          try self.insert(account)
        case .update(let account, let login):
          try self.update(account, login: login)
        case .delete(let login):
          try self.deleteAccount(login: login)
        }
      }
    }
  }

  private static func values(for account: HotlineServerAccount) -> [Value] {
    [
      .text(account.id),
      .text(account.login),
      .text(account.name),
      .integer(Int64(bitPattern: account.access.rawValue)),
      account.password.map { .blob($0.salt) } ?? .null,
      account.password.map { .blob($0.hash) } ?? .null,
      account.password.map { .integer(Int64($0.iterations)) } ?? .null,
    ]
  }

  private static func account(from row: Row) -> HotlineServerAccount {
    var password: HotlineServerPassword?
    if let salt = row.blob(3), let hash = row.blob(4) {
      password = HotlineServerPassword(salt: salt, hash: hash, iterations: row.int(5))
    }
    return HotlineServerAccount(
      login: row.text(0) ?? "",
      name: row.text(1) ?? "",
      access: HotlineUserAccessOptions(rawValue: UInt64(bitPattern: row.int64(2))),
      password: password
    )
  }

  // MARK: - Bans

  public func bans() throws -> [HotlineServerBan] {
    try self.rows("SELECT id, address, name, login, created, expires, reason, by_name, by_login FROM bans ORDER BY created DESC") { row in
      HotlineServerBan(
        id: row.int64(0),
        address: row.text(1) ?? "",
        name: row.text(2),
        login: row.text(3),
        created: Date(timeIntervalSince1970: row.double(4)),
        expires: row.optionalDouble(5).map(Date.init(timeIntervalSince1970:)),
        reason: row.text(6),
        bannedBy: row.text(7),
        bannedByLogin: row.text(8)
      )
    }
  }

  /// Saves a ban, and gives it back with its id.
  @discardableResult
  public func add(_ ban: HotlineServerBan) throws -> HotlineServerBan {
    try self.run("INSERT INTO bans (address, name, login, created, expires, reason, by_name, by_login) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)", [
      .text(ban.address),
      ban.name.map(Value.text) ?? .null,
      ban.login.map(Value.text) ?? .null,
      .double(ban.created.timeIntervalSince1970),
      ban.expires.map { .double($0.timeIntervalSince1970) } ?? .null,
      ban.reason.map(Value.text) ?? .null,
      ban.bannedBy.map(Value.text) ?? .null,
      ban.bannedByLogin.map(Value.text) ?? .null,
    ])
    var saved = ban
    saved.id = sqlite3_last_insert_rowid(self.db)
    return saved
  }

  public func removeBan(id: Int64) throws {
    try self.run("DELETE FROM bans WHERE id = ?1", [.integer(id)])
  }

  // MARK: - Copies

  /// Puts what was read from another database into this one, which should be new, all at once.
  public func insert(_ contents: Contents) throws {
    self.boardVersion &+= 1
    self.newsVersion &+= 1
    try self.transaction {
      for account in contents.accounts where try self.account(login: account.login) == nil {
        try self.insert(account)
      }
      for ban in contents.bans {
        try self.add(ban)
      }
      for entry in contents.activity {
        try self.write(entry)
      }
      for (hour, counts) in contents.statistics {
        try self.add(counts, to: hour)
      }
      for post in contents.boardPosts.prefix(Self.boardPostsKept).reversed() {
        _ = try self.writeBoardPost(name: post.name, login: post.login, address: post.address, said: post.said, at: post.posted, hidden: post.isHidden)
      }
      try self.writeNews(contents.newsItems, contents.newsArticles, feeds: contents.newsFeeds, seen: contents.newsFeedSeen)
    }
    if let last = contents.activity.map(\.id).max() {
      self.activity.advance(past: last)
    }
  }

  /// Runs `work` in one transaction: all of it's kept, or none of it if it throws.
  func transaction(_ work: () throws -> Void) throws {
    guard let db = self.db else {
      return
    }
    try Self.execute("BEGIN IMMEDIATE", on: db)
    do {
      try work()
      try Self.execute("COMMIT", on: db)
    } catch {
      try? Self.execute("ROLLBACK", on: db)
      throw error
    }
  }

  /// Closes it, after which it can't be used, so its file can be moved.
  public func close() {
    for statement in self.statements.values {
      sqlite3_finalize(statement)
    }
    self.statements.removeAll()
    sqlite3_close(self.db)
    self.db = nil
  }

  /// Writes a consistent copy of the whole database to `url`, which mustn't exist yet.
  public func copy(to url: URL) throws {
    guard let db = self.db else {
      return
    }
    _ = db
    try self.run("VACUUM INTO ?1", [.text(url.path(percentEncoded: false))])
  }

  // MARK: - Statements

  enum Value {
    case null
    case integer(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
  }

  /// A row being read, by column.
  struct Row {
    let statement: OpaquePointer

    func isNull(_ column: Int32) -> Bool {
      sqlite3_column_type(self.statement, column) == SQLITE_NULL
    }

    func int(_ column: Int32) -> Int {
      Int(sqlite3_column_int64(self.statement, column))
    }

    func int64(_ column: Int32) -> Int64 {
      sqlite3_column_int64(self.statement, column)
    }

    func optionalInt64(_ column: Int32) -> Int64? {
      self.isNull(column) ? nil : self.int64(column)
    }

    func double(_ column: Int32) -> Double {
      sqlite3_column_double(self.statement, column)
    }

    func optionalDouble(_ column: Int32) -> Double? {
      self.isNull(column) ? nil : self.double(column)
    }

    func text(_ column: Int32) -> String? {
      guard let text = sqlite3_column_text(self.statement, column) else {
        return nil
      }
      return String(cString: text)
    }

    func blob(_ column: Int32) -> Data? {
      guard !self.isNull(column) else {
        return nil
      }
      let count = Int(sqlite3_column_bytes(self.statement, column))
      guard count > 0, let bytes = sqlite3_column_blob(self.statement, column) else {
        return Data()
      }
      return Data(bytes: bytes, count: count)
    }
  }

  private func prepared(_ sql: String) throws -> OpaquePointer {
    if let statement = self.statements[sql] {
      sqlite3_reset(statement)
      sqlite3_clear_bindings(statement)
      return statement
    }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(self.db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw self.failure()
    }
    self.statements[sql] = statement
    return statement
  }

  private func bind(_ values: [Value], to statement: OpaquePointer) throws {
    try Self.bind(values, to: statement, in: self.db)
  }

  private static func bind(_ values: [Value], to statement: OpaquePointer, in db: OpaquePointer?) throws {
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (index, value) in values.enumerated() {
      let position = Int32(index + 1)
      let result: Int32
      switch value {
      case .null:
        result = sqlite3_bind_null(statement, position)
      case .integer(let integer):
        result = sqlite3_bind_int64(statement, position, integer)
      case .double(let double):
        result = sqlite3_bind_double(statement, position, double)
      case .text(let text):
        // By its length, so a NUL in it can't cut it short, and make it something else.
        result = sqlite3_bind_text(statement, position, text, Int32(clamping: text.utf8.count), transient)
      case .blob(let data):
        result = data.withUnsafeBytes { bytes in
          sqlite3_bind_blob(statement, position, bytes.baseAddress, Int32(bytes.count), transient)
        }
      }
      guard result == SQLITE_OK else {
        throw Failure.sqlite(code: sqlite3_errcode(db), message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "")
      }
    }
  }

  func run(_ sql: String, _ values: [Value] = []) throws {
    let statement = try self.prepared(sql)
    defer { sqlite3_reset(statement) }
    try self.bind(values, to: statement)
    guard sqlite3_step(statement) == SQLITE_DONE else {
      throw self.failure()
    }
  }

  func rows<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) -> T) throws -> [T] {
    let statement = try self.prepared(sql)
    defer { sqlite3_reset(statement) }
    try self.bind(values, to: statement)
    var results: [T] = []
    while true {
      let step = sqlite3_step(statement)
      if step == SQLITE_ROW {
        results.append(read(Row(statement: statement)))
      } else if step == SQLITE_DONE {
        return results
      } else {
        throw self.failure()
      }
    }
  }

  private func failure() -> Failure {
    Failure.sqlite(code: sqlite3_errcode(self.db), message: String(cString: sqlite3_errmsg(self.db)))
  }

  private static func execute(_ sql: String, on db: OpaquePointer) throws {
    var message: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
      let text = message.map { String(cString: $0) } ?? "SQLite failed."
      sqlite3_free(message)
      throw Failure.sqlite(code: sqlite3_errcode(db), message: text)
    }
  }

  // MARK: - Versions

  /// Brings the tables up to `currentVersion`, a version at a time, each in one transaction. One
  /// that a newer Hotline's moved on further is left alone, rather than used as if it were this
  /// version, which could lose what the newer one keeps.
  private static func migrate(_ db: OpaquePointer) throws {
    var statement: OpaquePointer?
    var version: Int32 = 0
    if sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW {
      version = sqlite3_column_int(statement, 0)
    }
    sqlite3_finalize(statement)
    guard version <= Self.currentVersion else {
      throw Failure.newerVersion(version)
    }

    while version < Self.currentVersion {
      let next = version + 1
      try execute("BEGIN IMMEDIATE", on: db)
      do {
        try execute(Self.migrations[Int(next)], on: db)
        try execute("PRAGMA user_version = \(next)", on: db)
        try execute("COMMIT", on: db)
      } catch {
        try? execute("ROLLBACK", on: db)
        throw error
      }
      version = next
    }
  }

  /// What each version adds, by version number. Earlier entries never change once released.
  private static let migrations: [String] = [
    "",
    """
    CREATE TABLE accounts (
      login_key TEXT PRIMARY KEY,
      login TEXT NOT NULL,
      name TEXT NOT NULL,
      access INTEGER NOT NULL,
      password_salt BLOB,
      password_hash BLOB,
      password_iterations INTEGER,
      created REAL NOT NULL
    );
    CREATE TABLE bans (
      id INTEGER PRIMARY KEY,
      address TEXT NOT NULL,
      name TEXT,
      login TEXT,
      created REAL NOT NULL,
      expires REAL
    );
    CREATE INDEX bans_by_address ON bans(address);
    CREATE TABLE activity (
      id INTEGER PRIMARY KEY,
      kind TEXT NOT NULL,
      visitor TEXT,
      started REAL NOT NULL,
      ended REAL,
      name TEXT,
      icon INTEGER,
      login TEXT,
      address TEXT,
      detail TEXT,
      count INTEGER NOT NULL DEFAULT 1,
      actor TEXT,
      actor_name TEXT,
      client INTEGER,
      secure INTEGER
    );
    CREATE INDEX activity_by_time ON activity(started);
    CREATE INDEX activity_by_visitor ON activity(visitor, started);
    CREATE INDEX activity_by_actor ON activity(actor, started) WHERE actor IS NOT NULL;
    CREATE TABLE statistics (
      hour INTEGER PRIMARY KEY,
      visits INTEGER NOT NULL DEFAULT 0,
      chat_messages INTEGER NOT NULL DEFAULT 0,
      private_messages INTEGER NOT NULL DEFAULT 0,
      downloads INTEGER NOT NULL DEFAULT 0,
      uploads INTEGER NOT NULL DEFAULT 0,
      bytes_sent INTEGER NOT NULL DEFAULT 0,
      bytes_received INTEGER NOT NULL DEFAULT 0
    );
    """,
    // The message board, a post to a row, and news: folders of topics, a row each, under their
    // parent, 0 at the top, and topics' articles, numbered in each, with how long each is. Text a
    // classic client wrote keeps its bytes too, with their encoding. Ids are never used again, so
    // one found before a change can't name something else after it. A new server's news starts
    // with one topic.
    """
    CREATE TABLE board_posts (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      posted REAL NOT NULL,
      name TEXT NOT NULL,
      login TEXT,
      address TEXT,
      text TEXT NOT NULL,
      original BLOB,
      original_encoding INTEGER
    );
    CREATE TABLE news_items (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      parent INTEGER NOT NULL,
      kind INTEGER NOT NULL,
      name TEXT NOT NULL,
      name_key TEXT NOT NULL,
      guid BLOB NOT NULL,
      posts INTEGER NOT NULL DEFAULT 1,
      deletes INTEGER NOT NULL DEFAULT 1,
      next_article INTEGER NOT NULL DEFAULT 1,
      created REAL NOT NULL,
      UNIQUE (parent, name_key)
    );
    CREATE TABLE news_articles (
      topic INTEGER NOT NULL REFERENCES news_items(id) ON DELETE CASCADE,
      number INTEGER NOT NULL,
      parent INTEGER NOT NULL,
      title TEXT NOT NULL,
      title_original BLOB,
      poster TEXT NOT NULL,
      login TEXT,
      address TEXT,
      posted REAL NOT NULL,
      flags INTEGER NOT NULL DEFAULT 0,
      size INTEGER NOT NULL,
      body TEXT NOT NULL,
      body_original BLOB,
      original_encoding INTEGER,
      PRIMARY KEY (topic, number)
    );
    CREATE INDEX news_articles_by_parent ON news_articles(topic, parent);
    INSERT INTO news_items (parent, kind, name, name_key, guid, created)
      VALUES (0, 3, 'General', 'general', randomblob(16), (julianday('now') - 2440587.5) * 86400.0);
    """,
    // A post the host hides is kept, for them, but sent to no one.
    """
    ALTER TABLE board_posts ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0;
    """,
    // A topic's feed, when it has one: where it's fetched from, what the feed calls itself, what
    // to ask it with next, when it was last checked, and why that didn't work, when it didn't.
    // And what's been taken from each topic's feeds, by a hash of the feed's address and what the
    // entry's known by, kept when the feed isn't, so nothing deleted comes back.
    """
    CREATE TABLE news_feeds (
      topic INTEGER PRIMARY KEY REFERENCES news_items(id) ON DELETE CASCADE,
      url TEXT NOT NULL,
      title TEXT,
      etag TEXT,
      last_modified TEXT,
      checked REAL,
      problem TEXT
    );
    CREATE TABLE news_feed_seen (
      topic INTEGER NOT NULL REFERENCES news_items(id) ON DELETE CASCADE,
      identity BLOB NOT NULL,
      PRIMARY KEY (topic, identity)
    ) WITHOUT ROWID;
    """,
    // A feed that came from a backup waits for the host to check it, as they didn't choose it.
    """
    ALTER TABLE news_feeds ADD COLUMN paused INTEGER NOT NULL DEFAULT 0;
    """,
    // When a feed's due to be checked again, by itself and as its topic's opened, how many checks
    // of it in a row have failed, and how long it asks to be left between checks, by what it says
    // of itself.
    """
    ALTER TABLE news_feeds ADD COLUMN due REAL;
    ALTER TABLE news_feeds ADD COLUMN opened_due REAL;
    ALTER TABLE news_feeds ADD COLUMN failures INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE news_feeds ADD COLUMN feed_wait REAL;
    """,
    // Why someone was banned, and who banned them: an admin, by the name they had then and their
    // account, or the host, for neither.
    """
    ALTER TABLE bans ADD COLUMN reason TEXT;
    ALTER TABLE bans ADD COLUMN by_name TEXT;
    ALTER TABLE bans ADD COLUMN by_login TEXT;
    """,
    // Where each bundle and category is among those beside it, as the host arranges them, from
    // the order of their names, as they were listed before, so nothing moves.
    """
    ALTER TABLE news_items ADD COLUMN position INTEGER NOT NULL DEFAULT 0;
    UPDATE news_items SET position = (
      SELECT ranked.place FROM (
        SELECT id, ROW_NUMBER() OVER (PARTITION BY parent ORDER BY name COLLATE NOCASE, id) - 1 AS place FROM news_items
      ) AS ranked WHERE ranked.id = news_items.id
    );
    """,
    // Feeds of their own, a topic having as many as it's given, each known by its own number, and
    // no address twice in one topic, with everything each topic's feed had kept.
    """
    CREATE TABLE news_feeds_each (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      topic INTEGER NOT NULL REFERENCES news_items(id) ON DELETE CASCADE,
      url TEXT NOT NULL,
      title TEXT,
      etag TEXT,
      last_modified TEXT,
      checked REAL,
      problem TEXT,
      paused INTEGER NOT NULL DEFAULT 0,
      due REAL,
      opened_due REAL,
      failures INTEGER NOT NULL DEFAULT 0,
      feed_wait REAL,
      UNIQUE (topic, url)
    );
    INSERT INTO news_feeds_each (topic, url, title, etag, last_modified, checked, problem, paused, due, opened_due, failures, feed_wait)
      SELECT topic, url, title, etag, last_modified, checked, problem, paused, due, opened_due, failures, feed_wait FROM news_feeds ORDER BY topic;
    DROP TABLE news_feeds;
    ALTER TABLE news_feeds_each RENAME TO news_feeds;
    """,
    // Topics where only admins start threads, and everyone else replies.
    """
    ALTER TABLE news_items ADD COLUMN only_admins_start_threads INTEGER NOT NULL DEFAULT 0;
    """,
  ]
}

// MARK: - From Elsewhere

extension HotlineServerDatabase {
  /// What's read from a database from somewhere else, ready to go into a new one.
  public struct Contents: Sendable {
    public var accounts: [HotlineServerAccount] = []
    public var bans: [HotlineServerBan] = []
    public var activity: [HotlineServerActivity] = []
    /// How busy it was, by the hour, as hours since 1970.
    public var statistics: [Int64: HotlineServerStatistics] = [:]
    /// The message board's posts, the newest first.
    public var boardPosts: [HotlineServerBoardPost] = []
    /// News: bundles and categories, parents first, and their articles.
    var newsItems: [NewsItemCopy] = []
    var newsArticles: [NewsArticleCopy] = []
    var newsFeeds: [NewsFeedCopy] = []
    var newsFeedSeen: [NewsFeedSeenCopy] = []
  }

  /// Reads a database that came from somewhere else, as an imported server's, trusting nothing
  /// about it. It's opened only to read, with nothing in it allowed to run, and only so much time
  /// to answer. Only the columns a server has are read, from tables, not anything posing as one,
  /// and no more rows than a server keeps, each as a server would have made it.
  public static func readUntrusted(_ url: URL, within timeout: Duration = .seconds(30)) throws -> Contents {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(url.path(percentEncoded: false), &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let db = handle else {
      sqlite3_close(handle)
      throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "That isn't a server's database.")
    }
    defer { sqlite3_close(db) }

    // Nothing in it runs, nothing it holds is huge, and nothing takes longer than `timeout`.
    try Self.execute("PRAGMA trusted_schema = OFF", on: db)
    sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 1024 * 1024)
    let deadline = Deadline(ContinuousClock.now + timeout)
    sqlite3_progress_handler(db, 10_000, { context in
      guard let context else {
        return 0
      }
      return ContinuousClock.now >= Unmanaged<Deadline>.fromOpaque(context).takeUnretainedValue().end ? 1 : 0
    }, Unmanaged.passUnretained(deadline).toOpaque())

    return try withExtendedLifetime(deadline) {
      guard try Self.select("PRAGMA quick_check", on: db, { $0.text(0) }).first == "ok" else {
        throw Failure.sqlite(code: SQLITE_CORRUPT, message: "That server's database is damaged.")
      }
      let version = try Self.select("PRAGMA user_version", on: db, { $0.int(0) }).first ?? 0
      guard version <= Int(Self.currentVersion) else {
        throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "That server was made by a newer Hotline.")
      }
      // Plain tables only: a virtual one runs code of its own over what it holds, and one with
      // hidden or generated columns can make far more than the file holds.
      let tables = Set(try Self.select("SELECT name FROM sqlite_master WHERE type = 'table' AND sql LIKE 'CREATE TABLE%'", on: db, { $0.text(0) }).compactMap { $0 }.filter { name in
        (try? Self.select("SELECT COUNT(*) FROM pragma_table_xinfo(?1) WHERE hidden != 0", on: db, values: [.text(name)]) { $0.int(0) }.first) == 0
      })

      var contents = Contents()
      var keys = Set<String>()
      if tables.contains("accounts") {
        let accounts = try Self.select("SELECT login, name, access, password_salt, password_hash, password_iterations FROM accounts LIMIT \(HotlineServer.maxAccounts)", on: db) { row in
          Self.untrustedAccount(from: row)
        }
        for account in accounts.compactMap({ $0 }) where keys.insert(account.id).inserted {
          contents.accounts.append(account)
        }
      }
      if tables.contains("bans") {
        // Why, and by whom, from a server that kept them.
        let more = version >= 7 ? ", reason, by_name, by_login" : ""
        contents.bans = try Self.select("SELECT address, name, login, created, expires\(more) FROM bans ORDER BY created DESC LIMIT 10000", on: db) { row in
          let address = HotlineServerText.name(row.text(0) ?? "")
          guard !address.isEmpty, address.count <= 64 else {
            return nil
          }
          let named = { (column: Int32) in
            version >= 7 ? row.text(column).map { HotlineServerText.name($0) }.flatMap { $0.isEmpty ? nil : $0 } : nil
          }
          return HotlineServerBan(
            address: address,
            name: row.text(1).map { HotlineServerText.name($0) },
            login: row.text(2).map { HotlineServerText.name($0) },
            created: Self.date(row.double(3)) ?? .now,
            expires: row.optionalDouble(4).flatMap(Self.date),
            reason: version >= 7 ? HotlineServerBan.reason(row.text(5)) : nil,
            bannedBy: named(6),
            bannedByLogin: named(7)
          )
        }.compactMap { $0 }
      }
      if tables.contains("activity") {
        let kept = HotlineServer.activityKept.chat + HotlineServer.activityKept.other
        contents.activity = try Self.select("SELECT \(Self.activityColumns) FROM activity ORDER BY id DESC LIMIT \(kept)", on: db) { row in
          Self.untrustedActivity(from: row)
        }.compactMap { $0 }.reversed()
      }
      if tables.contains("statistics") {
        // Hours from 1970 to well past now, no more than are kept.
        let hours = Int64(HotlineServerDatabase.statisticsKept / 3_600)
        let rows = try Self.select("SELECT \(Self.statisticsColumns) FROM statistics WHERE hour BETWEEN 0 AND 10000000 ORDER BY hour DESC LIMIT \(hours)", on: db) { row in
          (row.int64(0), Self.statistics(from: row))
        }
        contents.statistics = Dictionary(rows, uniquingKeysWith: +)
      }
      if tables.contains("board_posts") {
        // Hidden, as one from before posts could be has none.
        let columns = Set(try Self.select("SELECT name FROM pragma_table_info('board_posts')", on: db) { $0.text(0) }.compactMap { $0 })
        let hidden = columns.contains("hidden") ? "hidden" : "0"
        contents.boardPosts = try Self.select("SELECT id, posted, name, login, address, text, original, original_encoding, \(hidden) FROM board_posts ORDER BY id DESC LIMIT \(Self.boardPostsKept)", on: db) { row in
          Self.untrustedBoardPost(from: row)
        }.compactMap { $0 }
      }
      (contents.newsItems, contents.newsArticles) = try Self.untrustedNews(from: db, tables: tables)
      (contents.newsFeeds, contents.newsFeedSeen) = try Self.untrustedNewsFeeds(from: db, tables: tables, items: contents.newsItems)
      return contents
    }
  }

  /// A post as a server would have kept it, from a row of one that came from elsewhere, tidied
  /// as it would have been when posted, or nil for one no server could have.
  private static func untrustedBoardPost(from row: Row) -> HotlineServerBoardPost? {
    guard let posted = Self.date(row.double(1)) else {
      return nil
    }
    let original = row.blob(6).map { Array($0.prefix(HotlineServer.boardPostLimit)) }
    let code = row.optionalInt64(7).map { $0 == 2 ? Int64(2) : Int64(1) }
    var said = HotlineServerTextEncodingCode.said(String((row.text(5) ?? "").prefix(HotlineServer.boardPostLimit)), original: original.map { Data($0) }, code: original == nil ? nil : code)
    said = HotlineServerText.text(said, limit: HotlineServer.boardPostLimit)
    guard !said.text.isEmpty else {
      return nil
    }
    return HotlineServerBoardPost(
      id: 0, posted: posted, name: HotlineServerText.name(row.text(2) ?? ""),
      login: row.text(3).map { HotlineServerText.name($0) }, address: row.text(4).map { HotlineServerText.name($0) }, said: said,
      isHidden: row.int64(8) != 0
    )
  }

  /// An account as a server would have made it, from a row of one that came from elsewhere, or
  /// nil for one no server could have. A password that isn't one a server makes is kept as it is,
  /// so it can't be logged in with, rather than left out, which would leave the account open.
  private static func untrustedAccount(from row: Row) -> HotlineServerAccount? {
    let login = HotlineServerText.name(row.text(0) ?? "")
    guard !login.isEmpty else {
      return nil
    }
    var password: HotlineServerPassword?
    if !row.isNull(3) || !row.isNull(4) {
      password = HotlineServerPassword(salt: row.blob(3) ?? Data(), hash: row.blob(4) ?? Data(), iterations: row.int(5))
    }
    let name = HotlineServerText.name(row.text(1) ?? "")
    return HotlineServerAccount(
      login: login,
      name: name.isEmpty ? login : name,
      access: HotlineServer.access(UInt64(bitPattern: row.int64(2))),
      password: password
    )
  }

  /// An entry of activity as a server would have made it, from a row of one that came from
  /// elsewhere, or nil for one no server could have.
  private static func untrustedActivity(from row: Row) -> HotlineServerActivity? {
    // An ID no server could have made, as one near the most there can be, which would leave no
    // room for the next.
    guard let kind = HotlineServerActivity.Kind(rawValue: row.text(1) ?? ""), let started = Self.date(row.double(3)), row.int64(0) > 0, row.int64(0) < 1 << 53 else {
      return nil
    }
    func visitor(_ column: Int32) -> HotlineServerVisitor.ID? {
      row.text(column).flatMap { HotlineServerVisitor.isWellFormed($0) ? HotlineServerText.name($0, limit: (characters: 300, bytes: 300)) : nil }
    }
    func number(_ column: Int32, in range: ClosedRange<Int64>) -> Int64? {
      row.optionalInt64(column).map { range.clamp($0) }
    }
    let detailLimit = HotlineServerActivity.maxDetailBytes
    return HotlineServerActivity(
      id: row.int64(0),
      kind: kind,
      visitor: visitor(2),
      started: started,
      ended: row.optionalDouble(4).flatMap(Self.date),
      name: row.text(5).map { HotlineServerText.name($0) },
      iconID: number(6, in: 0...Int64(UInt16.max)).map(UInt16.init),
      login: row.text(7).map { HotlineServerText.name($0) },
      address: row.text(8).map { HotlineServerText.name($0) },
      detail: row.text(9).map { HotlineServerText.fitting(HotlineServerText.text($0, limit: detailLimit * 2), characters: detailLimit, bytes: detailLimit) },
      count: Int(number(10, in: 1...Int64(Int32.max)) ?? 1),
      actor: visitor(11),
      actorName: row.text(12).map { HotlineServerText.name($0) },
      clientVersion: number(13, in: 0...Int64(UInt16.max)).map(Int.init),
      isSecure: row.optionalInt64(14).map { $0 != 0 }
    )
  }

  /// A date from a database from elsewhere, if it's one.
  private static func date(_ seconds: Double) -> Date? {
    seconds.isFinite && abs(seconds) < 1e11 ? Date(timeIntervalSince1970: seconds) : nil
  }

  static func select<T>(_ sql: String, on db: OpaquePointer, values: [Value] = [], _ read: (Row) -> T) throws -> [T] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      sqlite3_finalize(statement)
      throw Failure.sqlite(code: sqlite3_errcode(db), message: "That isn't a server's database.")
    }
    defer { sqlite3_finalize(statement) }
    try Self.bind(values, to: statement, in: db)
    var results: [T] = []
    while true {
      switch sqlite3_step(statement) {
      case SQLITE_ROW:
        results.append(read(Row(statement: statement)))
      case SQLITE_DONE:
        return results
      default:
        throw Failure.sqlite(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
      }
    }
  }

  private final class Deadline {
    let end: ContinuousClock.Instant

    init(_ end: ContinuousClock.Instant) {
      self.end = end
    }
  }
}

/// Someone kept off a server, by the address they connected from, or a range of addresses, as
/// its host typed it.
public struct HotlineServerBan: Sendable, Equatable, Identifiable {
  public var id: Int64 = 0
  /// An address, an IPv6 network, as one person's is banned by, or a range, with "/".
  public var address: String
  /// Who it was, by the name they had when they were banned while on, or as the host wrote it.
  public var name: String?
  /// Their account, if they were on with one.
  public var login: String?
  public var created: Date = .now
  /// When it ends, or nil for never, or, for one for now, when the server stops.
  public var expires: Date?
  /// Why, as whoever banned them wrote it, if they did.
  public var reason: String?
  /// Who banned them: an admin, by the name they had then, and their account, or the host, in the
  /// app, for nil, or, for one for flooding, the server itself.
  public var bannedBy: String?
  public var bannedByLogin: String?
  /// Whether it's kept only while the server's on, rather than saved: one until it stops, or one
  /// for a while, after flooding.
  public var isForNow = false
  /// Whether the server made it, for sending too much, too fast.
  public var isForFlooding = false

  public init(
    id: Int64 = 0, address: String, name: String? = nil, login: String? = nil, created: Date = .now, expires: Date? = nil,
    reason: String? = nil, bannedBy: String? = nil, bannedByLogin: String? = nil, isForNow: Bool = false, isForFlooding: Bool = false
  ) {
    self.id = id
    self.address = address
    self.name = name
    self.login = login
    self.created = created
    self.expires = expires
    self.reason = reason
    self.bannedBy = bannedBy
    self.bannedByLogin = bannedByLogin
    self.isForNow = isForNow
    self.isForFlooding = isForFlooding
  }

  /// The most of a reason kept, in characters, which says why in a sentence or two.
  public static let reasonLimit = 200

  /// A reason, as whoever banned them wrote it: tidied to one line, no longer than `reasonLimit`,
  /// or nil for none.
  public static func reason(_ written: String?) -> String? {
    let line = HotlineServerText.name(written ?? "", limit: (characters: Self.reasonLimit, bytes: Self.reasonLimit * 4))
    return line.isEmpty ? nil : line
  }

  /// The addresses it covers.
  public var range: HotlineServerAddressRange? {
    HotlineServerAddressRange(self.address)
  }

  /// How long a ban lasts, as its host chooses.
  public enum Length: Hashable, Sendable, CaseIterable {
    case hour
    case day
    case week
    case untilServerStops
    case forGood

    /// How long it lasts, or nil for one that lasts until something else ends it.
    public var duration: TimeInterval? {
      switch self {
      case .hour: 3_600
      case .day: 86_400
      case .week: 604_800
      case .untilServerStops, .forGood: nil
      }
    }
  }

  /// Why what's typed can't be banned.
  public enum Problem: Error, Equatable, LocalizedError {
    case notAnAddress
    case thisMac
    case tooMany

    public var errorDescription: String? {
      switch self {
      case .notAnAddress: "That isn't an IP address, or a range of them."
      case .thisMac: "That would ban this Mac, which can't be banned."
      case .tooMany: "That's too many addresses to ban at once."
      }
    }
  }

  /// The widest a ban typed by hand can be, so no one shuts out everyone by a slip: a /8 for IPv4,
  /// sixteen million addresses, and a /32 for IPv6, the most an internet provider has.
  public static let widestIPv4 = 8
  public static let widestIPv6 = 32

  /// What a host typed to ban, as it's banned: an address, an IPv6 one by its network, as one
  /// person is, or a range, as "203.0.113.0/24" or "203.0.113.*" has it, or why it can't be.
  public static func target(of typed: String) -> Result<HotlineServerAddressRange, Problem> {
    let text = typed.trimmingCharacters(in: .whitespaces)
    let isOneAddress = !text.contains("/") && !text.contains("*")
    guard let range = HotlineServerAddressRange(isOneAddress ? HotlineServerGate.group(of: text) : text) else {
      return .failure(.notAnAddress)
    }
    guard range.prefix >= (range.isIPv4 ? Self.widestIPv4 : Self.widestIPv6) else {
      return .failure(.tooMany)
    }
    // Nothing of 127.0.0.0/8, as all of it's this Mac, which a ban that wide or wider holds.
    guard range.isIPv4 ? range.bytes[0] != 127 : !range.contains("::1") else {
      return .failure(.thisMac)
    }
    return .success(range)
  }
}
#endif
