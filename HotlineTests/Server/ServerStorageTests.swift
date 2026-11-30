import Foundation
import SQLite3
import Testing
@testable import Hotline

/// What a server keeps: its configuration file and its database.
struct ServerStorageTests {
  @Test func accountsRoundTripAndLoginsIgnoreCase() async throws {
    let database = try HotlineServerDatabase(url: nil)
    let password = HotlineServerPassword("hunter2", iterations: 1_000)
    try await database.insert(HotlineServerAccount(login: "Bea", name: "Bea", access: .admin, password: password))

    let read = try #require(try await database.account(login: "bea"))
    #expect(read.login == "Bea")
    #expect(read.access == .admin)
    #expect(read.password == password)

    await #expect(throws: HotlineServerDatabase.Failure.accountExists("BEA")) {
      try await database.insert(HotlineServerAccount(login: "BEA", name: "Other", access: .guest))
    }

    try await database.update(HotlineServerAccount(login: "bee", name: "Beatrice", access: .guest, password: password), login: "Bea")
    #expect(try await database.account(login: "bea") == nil)
    #expect(try await database.account(login: "bee")?.name == "Beatrice")

    try await database.deleteAccount(login: "bee")
    #expect(try await database.accounts().isEmpty)
  }

  @Test func bansKeepWhyAndWhoBannedThemInACopyToo() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Bans-\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    do {
      let database = try HotlineServerDatabase(url: url)
      try await database.add(HotlineServerBan(address: "203.0.113.0/24", name: "Spammers", reason: "Selling things in chat", bannedBy: "Ada", bannedByLogin: "ada"))
      #expect(try await database.bans().first?.reason == "Selling things in chat")
      await database.close()
    }
    let contents = try HotlineServerDatabase.readUntrusted(url)
    let fresh = try HotlineServerDatabase(url: nil)
    try await fresh.insert(contents)
    let copied = try #require(try await fresh.bans().first)
    #expect(copied.address == "203.0.113.0/24" && copied.name == "Spammers")
    #expect(copied.reason == "Selling things in chat" && copied.bannedBy == "Ada" && copied.bannedByLogin == "ada")
  }

  @Test func bansAndActivityAreKept() async throws {
    let database = try HotlineServerDatabase(url: nil)
    let ban = try await database.add(HotlineServerBan(address: "10.0.0.9", name: "Spammer", expires: .now.addingTimeInterval(3_600)))
    let saved = try await database.bans()
    #expect(saved.map(\.id) == [ban.id])
    #expect(saved.first?.address == "10.0.0.9")
    #expect(saved.first?.name == "Spammer")
    #expect(abs((saved.first?.expires?.timeIntervalSince1970 ?? 0) - (ban.expires?.timeIntervalSince1970 ?? 1)) < 0.001)
    try await database.removeBan(id: ban.id)
    #expect(try await database.bans().isEmpty)

    // A visit long ago, and one going on, which is written again when it ends.
    let log = database.activity
    let old = Date.now.addingTimeInterval(-40 * 86_400)
    log.note(HotlineServerActivity(kind: .visit, visitor: HotlineServerVisitor.address("10.0.0.1"), started: old, ended: old.addingTimeInterval(60), name: "Ada", address: "10.0.0.1"))
    let visit = log.beginVisit(HotlineServerActivity(kind: .visit, visitor: HotlineServerVisitor.account("Bea"), name: "Bea", login: "Bea", address: "10.0.0.2"))
    #expect(try await database.writeActivity())
    #expect(try await database.writeActivity() == false)
    #expect(try await database.activity(of: nil).map(\.name) == ["Bea", "Ada"])
    #expect(try await database.activity(of: nil).first?.ended == nil)
    log.endVisit(visit)
    try await database.writeActivity()
    // Found by their account however it's typed.
    #expect(try await database.activity(of: HotlineServerVisitor.account("BEA")).first?.ended != nil)

    try await database.pruneActivity(before: .now.addingTimeInterval(-30 * 86_400), keepingChat: 10, keepingOther: 10)
    #expect(try await database.activity(of: nil).map(\.name) == ["Bea"])
    try await database.clearActivity()
    #expect(try await database.activity(of: nil).isEmpty)
  }

  @Test func theDatabaseReopensAndCopiesWhole() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Server-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")

    var written: Int64 = 0
    do {
      let database = try HotlineServerDatabase(url: url)
      try await database.insert(HotlineServerAccount(login: "bea", name: "Bea", access: .guest))
      written = try #require(database.activity.note(HotlineServerActivity(kind: .started)))
      try await database.writeActivity()
      try await database.copy(to: folder.appending(component: "Copy.sqlite"))
    }
    for path in ["Server.sqlite", "Copy.sqlite"] {
      let reopened = try HotlineServerDatabase(url: folder.appending(component: path))
      #expect(try await reopened.accounts().map(\.login) == ["bea"])
      #expect(try await reopened.activity(of: nil).map(\.kind) == [.started])
      // What's noted next comes after what's there.
      #expect(try #require(reopened.activity.note(HotlineServerActivity(kind: .stopped))) > written)
    }
  }

  @Test func newsKeepsItsOrderAsAnOlderServerIsUpdated() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Server-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    do {
      // Made out of order by name, as an older server listed them by name anyway.
      let database = try HotlineServerDatabase(url: url)
      let games = try await database.makeNewsItem(.bundle, named: "Games", in: 0)
      _ = try await database.makeNewsItem(.category, named: "Chess", in: games.id)
      _ = try await database.makeNewsItem(.category, named: "backgammon", in: games.id)
      _ = try await database.makeNewsItem(.category, named: "Announcements", in: 0)
      await database.close()
    }
    // As a server from before they were arranged left it: no places, a version back.
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path(percentEncoded: false), &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "ALTER TABLE news_items DROP COLUMN position; ALTER TABLE news_items DROP COLUMN only_admins_start_threads; PRAGMA user_version = 7", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)

    // In the order it was listed in, by name in any case, with what's made after it, after.
    let updated = try HotlineServerDatabase(url: url)
    let top = try await updated.newsItems(in: 0)
    #expect(top.map(\.name) == ["Announcements", "Games", "General"])
    let games = try #require(top.first { $0.name == "Games" })
    #expect(try await updated.newsItems(in: games.id).map(\.name) == ["backgammon", "Chess"])
    _ = try await updated.makeNewsItem(.category, named: "About", in: 0)
    #expect(try await updated.newsItems(in: 0).map(\.name) == ["Announcements", "Games", "General", "About"])
  }

  @Test func aTopicsFeedIsKeptWholeAsAnOlderServerIsUpdated() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Server-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    var general: Int64 = 0
    do {
      let database = try HotlineServerDatabase(url: url)
      general = try #require(try await database.newsItems(in: 0).first { $0.name == "General" }).id
      await database.close()
    }
    // As a server from before topics had feeds of their own left it: one to a topic, a version
    // back, with everything it kept of it.
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path(percentEncoded: false), &db) == SQLITE_OK)
    let older = """
      DROP TABLE news_feeds;
      CREATE TABLE news_feeds (topic INTEGER PRIMARY KEY REFERENCES news_items(id) ON DELETE CASCADE, url TEXT NOT NULL, title TEXT, etag TEXT, last_modified TEXT, checked REAL, problem TEXT, paused INTEGER NOT NULL DEFAULT 0, due REAL, opened_due REAL, failures INTEGER NOT NULL DEFAULT 0, feed_wait REAL);
      INSERT INTO news_feeds VALUES (\(general), 'https://example.com/feed.xml', 'Releases', '"v1"', 'Sun, 29 Nov 2026 10:00:00 GMT', 1800000000, 'Timed out', 1, 1800001800, 1800000900, 2, 3600);
      ALTER TABLE news_items DROP COLUMN only_admins_start_threads;
      PRAGMA user_version = 8;
      """
    #expect(sqlite3_exec(db, older, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)

    let updated = try HotlineServerDatabase(url: url)
    let feeds = try await updated.newsFeeds(in: general)
    #expect(feeds.count == 1)
    let feed = try #require(feeds.first)
    #expect(feed.url.absoluteString == "https://example.com/feed.xml")
    #expect(feed.title == "Releases")
    #expect(feed.checked == Date(timeIntervalSince1970: 1_800_000_000))
    #expect(feed.problem == "Timed out")
    #expect(feed.isPaused)
    let checking = try #require(try await updated.newsFeedToCheck(feed.id))
    #expect(checking.topic == general && checking.etag == "\"v1\"" && checking.lastModified == "Sun, 29 Nov 2026 10:00:00 GMT")
    #expect(checking.failures == 2 && checking.wait == 3_600)
    #expect(try await updated.newsFeedTiming(for: feed.id) == HotlineServerDatabase.FeedTiming(due: Date(timeIntervalSince1970: 1_800_001_800), openedDue: Date(timeIntervalSince1970: 1_800_000_900), failures: 2, feedWait: 3_600))
    // And it takes another beside it now.
    _ = try await updated.addNewsFeed(try #require(URL(string: "https://example.com/other.xml")), to: general)
    #expect(try await updated.newsFeeds(in: general).count == 2)
  }

  @Test func aBackupKeepsTheNewsInOrderOrByNameFromAnOlderServer() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Server-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    do {
      let database = try HotlineServerDatabase(url: url)
      let games = try await database.makeNewsItem(.bundle, named: "Games", in: 0)
      _ = try await database.makeNewsItem(.category, named: "Chess", in: games.id)
      _ = try await database.makeNewsItem(.category, named: "Backgammon", in: games.id)
      let announcements = try await database.makeNewsItem(.category, named: "Announcements", in: 0, index: 0)
      _ = try await database.setOnlyAdminsStartThreads(true, in: announcements.id)
      await database.close()
    }
    let arranged = try HotlineServerDatabase(url: nil)
    try await arranged.insert(try HotlineServerDatabase.readUntrusted(url))
    let top = try await arranged.newsItems(in: 0)
    #expect(top.map(\.name) == ["Announcements", "General", "Games"])
    // Where only admins start threads, too.
    #expect(top.map(\.onlyAdminsStartThreads) == [true, false, false])
    #expect(try await arranged.newsItems(in: try #require(top.last).id).map(\.name) == ["Chess", "Backgammon"])

    // From a server that kept them by name, by name.
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path(percentEncoded: false), &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "ALTER TABLE news_items DROP COLUMN position; PRAGMA user_version = 7", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    let byName = try HotlineServerDatabase(url: nil)
    try await byName.insert(try HotlineServerDatabase.readUntrusted(url))
    let named = try await byName.newsItems(in: 0)
    #expect(named.map(\.name) == ["Announcements", "Games", "General"])
    #expect(try await byName.newsItems(in: try #require(named.first { $0.name == "Games" }).id).map(\.name) == ["Backgammon", "Chess"])
  }

  @Test func dataFromANewerHotlineIsLeftAlone() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Server-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    do {
      let database = try HotlineServerDatabase(url: url)
      try await database.insert(HotlineServerAccount(login: "bea", name: "Bea", access: .guest))
      await database.close()
    }
    // As a newer Hotline would leave it, a version on.
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path(percentEncoded: false), &db) == SQLITE_OK)
    sqlite3_exec(db, "PRAGMA user_version = \(HotlineServerDatabase.currentVersion + 1)", nil, nil, nil)
    sqlite3_close(db)

    #expect(throws: HotlineServerDatabase.Failure.newerVersion(HotlineServerDatabase.currentVersion + 1)) {
      _ = try HotlineServerDatabase(url: url)
    }
  }

  @Test func configurationReadsOlderAndNewerFiles() throws {
    let folder = HotlineServerFolder(url: FileManager.default.temporaryDirectory.appending(component: "Server-\(UUID())"))
    defer { try? FileManager.default.removeItem(at: folder.url) }

    // Nothing saved yet: the defaults.
    #expect(try folder.loadConfiguration() == HotlineServerConfiguration())

    var configuration = HotlineServerConfiguration()
    configuration.name = "The Rusty Modem"
    configuration.trackers = [.init(host: "hltracker.com")]
    configuration.limits.textBurst = 3_000
    try folder.save(configuration)
    #expect(try folder.loadConfiguration() == configuration)

    // A file from an older version, missing what's been added since, and with something a newer
    // one added, still reads.
    let older = #"{"version": 1, "configuration": {"name": "Old", "port": 6000, "agreement": "Be kind.", "somethingNew": true, "limits": {"textBurst": 4000}}}"#
    try Data(older.utf8).write(to: folder.configurationURL)
    let read = try folder.loadConfiguration()
    #expect(read.name == "Old")
    // From before they could be turned off: shown if there's one to show.
    #expect(read.showsAgreement)
    #expect(!read.showsBanner)
    #expect(read.port == 6000)
    #expect(read.encryption == HotlineServerConfiguration.Encryption())
    #expect(read.limits.textBurst == 4_000)
    #expect(read.limits.maxConnections == HotlineServerLimits().maxConnections)

    // One changed by hand, or from somewhere else, is kept to what a server can have.
    let wild = #"{"version": 1, "configuration": {"port": 65535, "activityDays": 100000, "encryption": {"port": 0}, "bannerInterval": [9223372036854775807, 0], "limits": {"maxConnections": 9223372036854775807, "requestsPerSecond": 0, "handshakeTimeout": [9223372036854775807, 0]}}}"#
    try Data(wild.utf8).write(to: folder.configurationURL)
    let kept = try folder.loadConfiguration()
    #expect(kept.port == 65_534)
    #expect(kept.activityDays == 366)
    #expect(kept.recordsChat == false)
    #expect(kept.encryption.port == 1)
    #expect(kept.bannerInterval == .seconds(86_400))
    #expect(kept.limits.maxConnections == 10_000)
    #expect(kept.limits.requestsPerSecond == 0.1)
    #expect(kept.limits.handshakeTimeout == .seconds(86_400))
  }

  @Test func theServersNameAndDescriptionFitWhereverTheyGo() throws {
    var configuration = HotlineServerConfiguration()

    // One line, without invisible characters or ones that turn text around, and trimmed.
    configuration.name = "  The Rusty\u{200B} Modem\r\n"
    #expect(configuration.name == "The Rusty Modem")
    configuration.description = "Dial-up\nnostalgia\u{202E}, every night\t "
    #expect(configuration.description == "Dial-up nostalgia, every night")

    // A name's no longer than one on the local network can be, 63 bytes, cut before a character
    // that won't fit whole.
    configuration.name = String(repeating: "a", count: 60) + "🎉🎉"
    #expect(configuration.name == String(repeating: "a", count: 60))
    #expect(HotlineServerConfiguration.fittingName(String(repeating: "é", count: 40)) == String(repeating: "é", count: 31))

    // A description's as long as a tracker listing carries, 255 bytes: in Mac OS Roman when it
    // can be, where an é is one byte, or else UTF-8, where it's two.
    configuration.description = String(repeating: "é", count: 300)
    #expect(configuration.description == String(repeating: "é", count: 255))
    configuration.description = "🎉" + String(repeating: "é", count: 300)
    #expect(configuration.description == "🎉" + String(repeating: "é", count: 125))
    // A character that can't be in Mac OS Roman, typed at the end of a long description, is all
    // that's cut, not what was typed before it.
    let typed = String(repeating: "é", count: 200)
    #expect(HotlineServerConfiguration.fittingDescription(typed + "🎉") == typed)
    #expect(HotlineServerConfiguration.fittingDescription("Short") == "Short")

    // Read back the same way, whatever the file says.
    let long = String(repeating: "x", count: 300)
    let file = #"{"name": "\tLine one\nline two \u200B", "description": "\#(long)"}"#
    let read = try JSONDecoder().decode(HotlineServerConfiguration.self, from: Data(file.utf8))
    #expect(read.name == "Line one line two")
    #expect(read.description == String(repeating: "x", count: 255))
  }
}
