#if os(macOS)
import Foundation

/// News: bundles and categories, a row each under their parent, 0 at the top, and categories'
/// articles, numbered in each, from 1, and never numbered the same again.
extension HotlineServerDatabase {
  /// What's in a bundle, or at the top of the news for 0, in the order the host's arranged it,
  /// with how much is in each.
  public func newsItems(in parent: Int64) throws -> [HotlineServerNewsItem] {
    try self.rows("\(Self.newsItemSelect) WHERE n.parent = ?1 ORDER BY n.position, n.id", [.integer(parent)]) { row in
      Self.newsItem(from: row)
    }.compactMap { $0 }
  }

  public func newsItem(id: Int64) throws -> HotlineServerNewsItem? {
    try self.rows("\(Self.newsItemSelect) WHERE n.id = ?1", [.integer(id)]) { row in
      Self.newsItem(from: row)
    }.first ?? nil
  }

  /// How many bundles and categories there are, in all, and how many articles.
  public func newsCounts() throws -> (bundles: Int, categories: Int, articles: Int) {
    try self.rows("SELECT (SELECT COUNT(*) FROM news_items WHERE kind = 2), (SELECT COUNT(*) FROM news_items WHERE kind = 3), (SELECT COUNT(*) FROM news_articles)") { row in
      (row.int(0), row.int(1), row.int(2))
    }.first ?? (0, 0, 0)
  }

  /// Makes a bundle or category in `parent`, a bundle, or the top for 0, at `index` among what's
  /// there, or after it all for nil. Throws `newsItemExists` when something there has that name,
  /// in any case, `noSuchNewsItem` when `parent` has gone, and `newsFull` when it, or the news,
  /// holds as much as a server keeps, all as it's made, so nothing done meanwhile can get past them.
  func makeNewsItem(_ kind: HotlineServerNewsItem.Kind, named name: String, in parent: Int64, index: Int? = nil, at date: Date = .now) throws -> HotlineServerNewsItem {
    self.newsVersion &+= 1
    var item: HotlineServerNewsItem?
    try self.transaction {
      if parent != 0 {
        guard try self.rows("SELECT kind FROM news_items WHERE id = ?1", [.integer(parent)], { $0.int64(0) }).first == HotlineServerNewsItem.Kind.bundle.rawValue else {
          throw Failure.noSuchNewsItem
        }
      }
      let inParent = try self.rows("SELECT COUNT(*) FROM news_items WHERE parent = ?1", [.integer(parent)]) { $0.int(0) }.first ?? 0
      guard inParent < HotlineServer.newsItemsPerBundle, try self.countNewsItems() < HotlineServer.newsItemsLimit else {
        throw Failure.newsFull
      }
      // After everything there, however they've been numbered, then put in its place.
      let order = try self.newsOrder(in: parent)
      let end = try self.rows("SELECT COALESCE(MAX(position) + 1, 0) FROM news_items WHERE parent = ?1", [.integer(parent)]) { $0.int64(0) }.first ?? 0
      let made = try self.writeNewsItem(kind, named: name, in: parent, position: end, at: date)
      if let index, index < order.count {
        var arranged = order
        arranged.insert(made.id, at: max(0, index))
        try self.number(arranged)
      }
      item = made
    }
    guard let item else {
      throw Failure.noSuchNewsItem
    }
    return item
  }

  /// Writes a bundle or category, at `position` among what's beside it, in a transaction already
  /// going.
  private func writeNewsItem(_ kind: HotlineServerNewsItem.Kind, named name: String, in parent: Int64, position: Int64, at date: Date) throws -> HotlineServerNewsItem {
    var random = SystemRandomNumberGenerator()
    let guid = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &random) })
    do {
      try self.run(
        "INSERT INTO news_items (parent, kind, name, name_key, guid, created, position) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        [.integer(parent), .integer(kind.rawValue), .text(name), .text(Self.newsKey(for: name)), .blob(guid), .double(date.timeIntervalSince1970), .integer(position)]
      )
    } catch Failure.sqlite(let code, _) where code & 0xFF == 19 {
      // SQLITE_CONSTRAINT: the name's taken.
      throw Failure.newsItemExists
    }
    let id = try self.rows("SELECT last_insert_rowid()") { $0.int64(0) }.first ?? 0
    return HotlineServerNewsItem(id: id, parent: parent, kind: kind, name: name, count: 0, guid: guid, posts: 1, deletes: 1)
  }

  /// Deletes a bundle or category, with everything in it.
  public func deleteNewsItem(id: Int64) throws {
    self.newsVersion &+= 1
    try self.run(
      "DELETE FROM news_items WHERE id IN (WITH RECURSIVE inside(id) AS (SELECT ?1 UNION SELECT n.id FROM news_items n JOIN inside ON n.parent = inside.id) SELECT id FROM inside)",
      [.integer(id)]
    )
  }

  /// How many bundles and categories there are, in all.
  func countNewsItems() throws -> Int {
    try self.rows("SELECT COUNT(*) FROM news_items") { $0.int(0) }.first ?? 0
  }

  /// The names of the bundles a bundle or category is in, from the top, then its own, or nil when
  /// it's gone.
  public func newsPath(of id: Int64) throws -> [String]? {
    // No deeper than any could be, so nothing made by hand can loop it.
    let names = try self.rows(
      "WITH RECURSIVE up(id, parent, name, depth) AS (SELECT id, parent, name, 0 FROM news_items WHERE id = ?1 UNION ALL SELECT n.id, n.parent, n.name, up.depth + 1 FROM news_items n JOIN up ON n.id = up.parent WHERE up.depth < 64) SELECT name FROM up ORDER BY depth DESC",
      [.integer(id)]
    ) { $0.text(0) ?? "" }
    return names.isEmpty ? nil : names
  }

  /// Every bundle, with the names of those it's in, from the top, then its own, in order by them.
  public func newsBundles() throws -> [(id: Int64, path: [String])] {
    let rows = try self.rows("SELECT id, parent, name FROM news_items WHERE kind = 2") { row in
      (id: row.int64(0), parent: row.int64(1), name: row.text(2) ?? "")
    }
    let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    // No more steps up than news goes, so nothing made by hand can loop it.
    func path(of id: Int64) -> [String]? {
      var names: [String] = []
      var current = id
      while current != 0 {
        guard let row = byID[current], names.count < 64 else {
          return nil
        }
        names.append(row.name)
        current = row.parent
      }
      return names.reversed()
    }
    return rows.compactMap { row in path(of: row.id).map { (id: row.id, path: $0) } }
      .sorted { $0.path.lexicographicallyPrecedes($1.path) { $0.localizedStandardCompare($1) == .orderedAscending } }
  }

  /// How many levels down a bundle or category is, counting it, or 0 for the top: what's made in
  /// it goes one deeper.
  func newsDepth(of id: Int64) throws -> Int {
    id == 0 ? 0 : try self.newsPath(of: id)?.count ?? 0
  }

  /// How many levels a bundle or category takes, with everything in it, counting it.
  func newsHeight(of id: Int64) throws -> Int {
    try self.rows(
      "WITH RECURSIVE down(id, depth) AS (SELECT ?1, 1 UNION ALL SELECT n.id, down.depth + 1 FROM news_items n JOIN down ON n.parent = down.id WHERE down.depth < 64) SELECT MAX(depth) FROM down",
      [.integer(id)]
    ) { $0.int(0) }.first ?? 1
  }

  /// Whether `id` is `outer`, or anything in it.
  func newsItem(_ id: Int64, isWithin outer: Int64) throws -> Bool {
    try !self.rows(
      "WITH RECURSIVE up(id, depth) AS (SELECT ?1, 0 UNION ALL SELECT n.parent, up.depth + 1 FROM news_items n JOIN up ON n.id = up.id WHERE up.id != 0 AND up.depth < 64) SELECT 1 FROM up WHERE id = ?2 LIMIT 1",
      [.integer(id), .integer(outer)]
    ) { $0.int(0) }.isEmpty
  }

  /// Renames a bundle or category, giving it back as it is now. Throws `newsItemExists` when
  /// something else in its bundle has that name, in any case, and `noSuchNewsItem` when it's gone.
  func renameNewsItem(id: Int64, to name: String) throws -> HotlineServerNewsItem {
    self.newsVersion &+= 1
    do {
      try self.run("UPDATE news_items SET name = ?2, name_key = ?3 WHERE id = ?1", [.integer(id), .text(name), .text(Self.newsKey(for: name))])
    } catch Failure.sqlite(let code, _) where code & 0xFF == 19 {
      // SQLITE_CONSTRAINT: the name's taken.
      throw Failure.newsItemExists
    }
    guard let item = try self.newsItem(id: id) else {
      throw Failure.noSuchNewsItem
    }
    return item
  }

  /// Moves a bundle or category, with everything in it, into a bundle, or to the top for 0, after
  /// what's there, giving it back as it is now. Throws `noSuchNewsItem` when either's gone, or where it's going isn't a
  /// bundle, `newsMoveInside` for a bundle going into itself or what's in it, `newsTooDeep` when
  /// what's in it would go deeper than news goes, `newsFull` when there's no room there, and
  /// `newsItemExists` when something there has its name, in any case, all as it's moved, so
  /// nothing done meanwhile can get past them.
  func moveNewsItem(id: Int64, into parent: Int64) throws -> HotlineServerNewsItem {
    self.newsVersion &+= 1
    var moved: HotlineServerNewsItem?
    try self.transaction {
      guard let item = try self.newsItem(id: id) else {
        throw Failure.noSuchNewsItem
      }
      guard item.parent != parent else {
        moved = item
        return
      }
      if parent != 0 {
        guard try self.newsItem(id: parent)?.kind == .bundle else {
          throw Failure.noSuchNewsItem
        }
        guard try !self.newsItem(parent, isWithin: id) else {
          throw Failure.newsMoveInside
        }
      }
      guard try self.newsDepth(of: parent) + self.newsHeight(of: id) <= HotlineServer.newsDepthLimit else {
        throw Failure.newsTooDeep
      }
      let inParent = try self.rows("SELECT COUNT(*) FROM news_items WHERE parent = ?1", [.integer(parent)]) { $0.int(0) }.first ?? 0
      guard inParent < HotlineServer.newsItemsPerBundle else {
        throw Failure.newsFull
      }
      do {
        try self.run(
          "UPDATE news_items SET parent = ?2, position = (SELECT COALESCE(MAX(position) + 1, 0) FROM news_items WHERE parent = ?2) WHERE id = ?1",
          [.integer(id), .integer(parent)]
        )
      } catch Failure.sqlite(let code, _) where code & 0xFF == 19 {
        throw Failure.newsItemExists
      }
      moved = try self.newsItem(id: id)
    }
    guard let moved else {
      throw Failure.noSuchNewsItem
    }
    return moved
  }

  /// Puts bundles and categories that are in `parent` at `index` among the others there, in the
  /// order given, as one change. Any that aren't there are passed over.
  func placeNewsItems(_ ids: [Int64], in parent: Int64, at index: Int) throws {
    self.newsVersion &+= 1
    try self.transaction {
      let order = try self.newsOrder(in: parent)
      let there = Set(order)
      let placing = ids.filter { there.contains($0) }
      let placingSet = Set(placing)
      var arranged = order.filter { !placingSet.contains($0) }
      arranged.insert(contentsOf: placing, at: min(max(0, index), arranged.count))
      try self.number(arranged)
    }
  }

  /// Has only admins start threads in a category, or everyone who can post, giving it back as it
  /// is now. Throws `noSuchNewsItem` when it's not a category in the news.
  func setOnlyAdminsStartThreads(_ only: Bool, in category: Int64) throws -> HotlineServerNewsItem {
    self.newsVersion &+= 1
    try self.run("UPDATE news_items SET only_admins_start_threads = ?2 WHERE id = ?1 AND kind = 3", [.integer(category), .integer(only ? 1 : 0)])
    guard let item = try self.newsItem(id: category), item.kind == .category else {
      throw Failure.noSuchNewsItem
    }
    return item
  }

  /// Puts what's in a bundle, or at the top for 0, in order by name, as the Finder sorts names.
  func sortNewsItems(in parent: Int64) throws {
    self.newsVersion &+= 1
    try self.transaction {
      let named = try self.rows("SELECT id, name FROM news_items WHERE parent = ?1 ORDER BY position, id", [.integer(parent)]) { row in
        (id: row.int64(0), name: row.text(1) ?? "")
      }
      let sorted = named.enumerated().sorted { first, second in
        switch first.element.name.localizedStandardCompare(second.element.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: first.offset < second.offset
        }
      }
      try self.number(sorted.map(\.element.id))
    }
  }

  /// What's in a bundle, or at the top for 0, in order, by id.
  private func newsOrder(in parent: Int64) throws -> [Int64] {
    try self.rows("SELECT id FROM news_items WHERE parent = ?1 ORDER BY position, id", [.integer(parent)]) { $0.int64(0) }
  }

  /// Numbers bundles and categories beside each other in the order given, in a transaction
  /// already going.
  private func number(_ ids: [Int64]) throws {
    for (position, id) in ids.enumerated() {
      try self.run("UPDATE news_items SET position = ?2 WHERE id = ?1 AND position != ?2", [.integer(id), .integer(Int64(position))])
    }
  }

  // MARK: - Articles

  /// A category's articles, without what they say, by number.
  public func newsArticles(in category: Int64) throws -> [HotlineServerNewsArticle] {
    try self.rows(
      "SELECT number, parent, title, title_original, original_encoding, poster, login, address, posted, flags, size FROM news_articles WHERE topic = ?1 ORDER BY number",
      [.integer(category)]
    ) { row in
      HotlineServerNewsArticle(
        number: row.int64(0), parent: row.int64(1),
        title: HotlineServerTextEncodingCode.said(row.text(2) ?? "", original: row.blob(3), code: row.optionalInt64(4)),
        poster: row.text(5) ?? "", login: row.text(6), address: row.text(7),
        posted: Date(timeIntervalSince1970: row.double(8)), flags: row.int64(9), body: nil, size: row.int(10)
      )
    }
  }

  /// An article, with what it says.
  public func newsArticle(in category: Int64, number: Int64) throws -> HotlineServerNewsArticle? {
    try self.rows(
      "SELECT number, parent, title, title_original, original_encoding, poster, login, address, posted, flags, body, body_original, size FROM news_articles WHERE topic = ?1 AND number = ?2",
      [.integer(category), .integer(number)]
    ) { row in
      let code = row.optionalInt64(4)
      return HotlineServerNewsArticle(
        number: row.int64(0), parent: row.int64(1),
        title: HotlineServerTextEncodingCode.said(row.text(2) ?? "", original: row.blob(3), code: code),
        poster: row.text(5) ?? "", login: row.text(6), address: row.text(7),
        posted: Date(timeIntervalSince1970: row.double(8)), flags: row.int64(9),
        body: HotlineServerTextEncodingCode.said(row.text(10) ?? "", original: row.blob(11), code: code), size: row.int(12)
      )
    }.first
  }

  /// Where an article is among the rest: the replies before and after it to what it replies to,
  /// or the threads before and after it, and its first reply, each 0 for none, each found on its
  /// own, without reading the rest.
  func newsLinks(in category: Int64, number: Int64, parent: Int64) throws -> (previous: Int64, next: Int64, firstReply: Int64) {
    let values: [Value] = [.integer(category), .integer(parent), .integer(number)]
    let previous = try self.rows("SELECT MAX(number) FROM news_articles WHERE topic = ?1 AND parent = ?2 AND number < ?3", values) { $0.optionalInt64(0) }.first ?? nil
    let next = try self.rows("SELECT MIN(number) FROM news_articles WHERE topic = ?1 AND parent = ?2 AND number > ?3", values) { $0.optionalInt64(0) }.first ?? nil
    let firstReply = try self.rows("SELECT MIN(number) FROM news_articles WHERE topic = ?1 AND parent = ?2", [.integer(category), .integer(number)]) { $0.optionalInt64(0) }.first ?? nil
    return (previous ?? 0, next ?? 0, firstReply ?? 0)
  }

  /// Posts an article to a category, replying to `parent`, or to none for 0, or an article
  /// that isn't there, giving back its number. Throws `noSuchNewsItem` when the category's gone,
  /// and `newsFull` when it holds as many as a server keeps, both as it's posted.
  func postNewsArticle(in category: Int64, replyingTo parent: Int64, title: HotlineServerText.Said, poster: String, login: String?, address: String?, flags: Int64, body: HotlineServerText.Said, at date: Date = .now) throws -> Int64 {
    var number: Int64 = 0
    try self.transaction {
      number = try self.writeNewsArticle(in: category, replyingTo: parent, title: title, poster: poster, login: login, address: address, flags: flags, body: body, at: date)
    }
    return number
  }

  /// Writes an article, in a transaction already going.
  func writeNewsArticle(in category: Int64, replyingTo parent: Int64, title: HotlineServerText.Said, poster: String, login: String?, address: String?, flags: Int64, body: HotlineServerText.Said, at date: Date) throws -> Int64 {
    self.newsVersion &+= 1
    guard let number = try self.rows("SELECT next_article FROM news_items WHERE id = ?1 AND kind = 3", [.integer(category)], { $0.int64(0) }).first else {
      throw Failure.noSuchNewsItem
    }
    // Numbers clients can tell apart, and no more articles than a category keeps.
    guard number <= Int64(UInt32.max), try self.countNewsArticles(in: category) < HotlineServer.newsArticlesPerCategory else {
      throw Failure.newsFull
    }
    let replyingTo = try self.rows("SELECT 1 FROM news_articles WHERE topic = ?1 AND number = ?2", [.integer(category), .integer(parent)]) { $0.int(0) }.isEmpty ? 0 : parent
    try self.insertNewsArticle(in: category, number: number, parent: replyingTo, title: title, poster: poster, login: login, address: address, posted: date, flags: flags, body: body)
    try self.run("UPDATE news_items SET next_article = next_article + 1, posts = posts + 1 WHERE id = ?1", [.integer(category)])
    return number
  }

  /// Puts an article in, as numbered, with how long it is, to list without reading what it says.
  private func insertNewsArticle(in category: Int64, number: Int64, parent: Int64, title: HotlineServerText.Said, poster: String, login: String?, address: String?, posted: Date, flags: Int64, body: HotlineServerText.Said) throws {
    // A classic client wrote both in one encoding, which is kept once.
    let code = HotlineServerTextEncodingCode.code(for: body) ?? HotlineServerTextEncodingCode.code(for: title)
    let size = body.original?.count ?? body.text.utf8.count
    try self.run(
      "INSERT OR IGNORE INTO news_articles (topic, number, parent, title, title_original, poster, login, address, posted, flags, size, body, body_original, original_encoding) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)",
      [
        .integer(category), .integer(number), .integer(parent), .text(title.text), title.original.map { .blob(Data($0)) } ?? .null,
        .text(poster), login.map(Value.text) ?? .null, address.map(Value.text) ?? .null, .double(posted.timeIntervalSince1970), .integer(flags),
        .integer(Int64(size)), .text(body.text), body.original.map { .blob(Data($0)) } ?? .null, code.map(Value.integer) ?? .null,
      ]
    )
  }

  /// Deletes an article: with its replies, and theirs, or, without, its first reply takes its
  /// place, and the rest of its replies become that one's, as 1.9 does. Gives back whether it
  /// was there.
  func deleteNewsArticle(in category: Int64, number: Int64, withReplies: Bool) throws -> Bool {
    self.newsVersion &+= 1
    var deleted = false
    try self.transaction {
      guard let parent = try self.rows("SELECT parent FROM news_articles WHERE topic = ?1 AND number = ?2", [.integer(category), .integer(number)], { $0.int64(0) }).first else {
        return
      }
      deleted = true
      if withReplies {
        try self.run(
          "DELETE FROM news_articles WHERE topic = ?1 AND number IN (WITH RECURSIVE thread(number) AS (SELECT ?2 UNION SELECT a.number FROM news_articles a JOIN thread ON a.parent = thread.number WHERE a.topic = ?1) SELECT number FROM thread)",
          [.integer(category), .integer(number)]
        )
      } else {
        try self.run("DELETE FROM news_articles WHERE topic = ?1 AND number = ?2", [.integer(category), .integer(number)])
        let replies = try self.rows("SELECT number FROM news_articles WHERE topic = ?1 AND parent = ?2 ORDER BY number", [.integer(category), .integer(number)]) { $0.int64(0) }
        if let first = replies.first {
          try self.run("UPDATE news_articles SET parent = ?3 WHERE topic = ?1 AND number = ?2", [.integer(category), .integer(first), .integer(parent)])
          try self.run("UPDATE news_articles SET parent = ?3 WHERE topic = ?1 AND parent = ?2 AND number != ?3", [.integer(category), .integer(number), .integer(first)])
        }
      }
      try self.run("UPDATE news_items SET deletes = deletes + 1 WHERE id = ?1", [.integer(category)])
    }
    return deleted
  }

  /// How many articles a category has.
  func countNewsArticles(in category: Int64) throws -> Int {
    try self.rows("SELECT COUNT(*) FROM news_articles WHERE topic = ?1", [.integer(category)]) { $0.int(0) }.first ?? 0
  }

  /// Whether a category has an article by that number.
  func hasNewsArticle(in category: Int64, number: Int64) throws -> Bool {
    try !self.rows("SELECT 1 FROM news_articles WHERE topic = ?1 AND number = ?2", [.integer(category), .integer(number)]) { $0.int(0) }.isEmpty
  }

  // MARK: - Feeds

  /// A topic's feeds, in the order they were given it.
  public func newsFeeds(in category: Int64) throws -> [HotlineServerNewsFeed] {
    try self.rows("SELECT id, topic, url, title, checked, problem, paused FROM news_feeds WHERE topic = ?1 ORDER BY id", [.integer(category)]) { row in
      Self.newsFeed(from: row)
    }.compactMap { $0 }
  }

  /// A feed, by its own number.
  public func newsFeed(id: Int64) throws -> HotlineServerNewsFeed? {
    try self.rows("SELECT id, topic, url, title, checked, problem, paused FROM news_feeds WHERE id = ?1", [.integer(id)]) { row in
      Self.newsFeed(from: row)
    }.first ?? nil
  }

  /// The feeds due to be checked by themselves, the longest due first, leaving out those waiting
  /// for the host.
  func newsFeedsDue(at date: Date) throws -> [Int64] {
    try self.rows("SELECT id FROM news_feeds WHERE paused = 0 AND (due IS NULL OR due <= ?1) ORDER BY due, id", [.double(date.timeIntervalSince1970)]) { row in
      row.int64(0)
    }
  }

  /// When the next feed's due to be checked by itself, of those that aren't waiting for the host.
  func nextNewsFeedDue() throws -> Date? {
    try self.rows("SELECT MIN(due) FROM news_feeds WHERE paused = 0", []) { row in
      row.optionalDouble(0).map { Date(timeIntervalSince1970: $0) }
    }.first ?? nil
  }

  /// A category's feeds that are due to be checked as the category's opened, leaving out those
  /// waiting for the host.
  func newsFeedsDueAsOpened(in category: Int64, at date: Date) throws -> [Int64] {
    try self.rows(
      "SELECT id FROM news_feeds WHERE topic = ?1 AND paused = 0 AND (opened_due IS NULL OR opened_due <= ?2) ORDER BY id",
      [.integer(category), .double(date.timeIntervalSince1970)]
    ) { row in
      row.int64(0)
    }
  }

  /// When a feed's due to be checked again, and how checking it's gone lately.
  func newsFeedTiming(for feed: Int64) throws -> FeedTiming? {
    try self.rows("SELECT due, opened_due, failures, feed_wait FROM news_feeds WHERE id = ?1", [.integer(feed)]) { row -> FeedTiming? in
      guard let due = row.optionalDouble(0), let openedDue = row.optionalDouble(1) else {
        return nil
      }
      return FeedTiming(due: Date(timeIntervalSince1970: due), openedDue: Date(timeIntervalSince1970: openedDue), failures: row.int(2), feedWait: row.optionalDouble(3))
    }.first ?? nil
  }

  /// What a feed is checked with: the topic it fills, where it is, what it said last time, so it
  /// can say it hasn't changed, how long it asks to be left, by what it says of itself, and how
  /// many checks of it in a row have failed, read at once, so they're of the same feed.
  struct FeedToCheck: Sendable {
    let topic: Int64
    let url: URL
    let etag: String?
    let lastModified: String?
    let wait: TimeInterval?
    let failures: Int
  }

  func newsFeedToCheck(_ feed: Int64) throws -> FeedToCheck? {
    try self.rows("SELECT topic, url, etag, last_modified, feed_wait, failures FROM news_feeds WHERE id = ?1", [.integer(feed)]) { row in
      URL(string: row.text(1) ?? "").map {
        FeedToCheck(topic: row.int64(0), url: $0, etag: row.text(2), lastModified: row.text(3), wait: row.optionalDouble(4), failures: row.int(5))
      }
    }.first ?? nil
  }

  /// When a feed's due to be checked again, by itself and as its topic's opened, worked out after
  /// a check, with how many checks of it in a row have failed, and how long it asks to be left, by
  /// what it says of itself, kept for when it hasn't changed, and doesn't say it again.
  struct FeedTiming: Sendable, Equatable {
    let due: Date
    let openedDue: Date
    let failures: Int
    let feedWait: TimeInterval?

    fileprivate var values: [Value] {
      [.double(self.due.timeIntervalSince1970), .double(self.openedDue.timeIntervalSince1970), .integer(Int64(self.failures)), self.feedWait.map(Value.double) ?? .null]
    }
  }

  /// Which of these entries of a category's feeds have been taken already.
  func newsFeedSeen(_ category: Int64, among identities: [Data]) throws -> Set<Data> {
    guard !identities.isEmpty else {
      return []
    }
    let marks = (0..<identities.count).map { "?\($0 + 2)" }.joined(separator: ", ")
    let found = try self.rows("SELECT identity FROM news_feed_seen WHERE topic = ?1 AND identity IN (\(marks))", [.integer(category)] + identities.map(Value.blob)) { row in
      row.blob(0)
    }
    return Set(found.compactMap { $0 })
  }

  /// Gives a category a feed, at `url`, beside any it has, and gives it back. One it has already,
  /// waiting for the host as it came from a backup, is checked by itself from now on instead.
  /// Throws `noSuchNewsItem` when it's not a category in the news, and why the feed can't be added:
  /// the category has it already, or it, or the server, has as many as it takes.
  func addNewsFeed(_ url: URL, to category: Int64) throws -> HotlineServerNewsFeed {
    var added: HotlineServerNewsFeed?
    try self.transaction {
      guard try self.newsItem(id: category)?.kind == .category else {
        throw Failure.noSuchNewsItem
      }
      let feeds = try self.newsFeeds(in: category)
      if let same = feeds.first(where: { $0.url.absoluteString == url.absoluteString }) {
        guard same.isPaused else {
          throw HotlineServerFeedFailure.alreadyAdded
        }
        try self.run("UPDATE news_feeds SET paused = 0 WHERE id = ?1", [.integer(same.id)])
        added = try self.newsFeed(id: same.id)
        return
      }
      guard feeds.count < HotlineServer.newsFeedsPerTopic else {
        throw HotlineServerFeedFailure.topicFeedsFull
      }
      let all = try self.rows("SELECT COUNT(*) FROM news_feeds") { $0.int(0) }.first ?? 0
      guard all < HotlineServer.newsFeedsLimit else {
        throw HotlineServerFeedFailure.serverFeedsFull
      }
      try self.run("INSERT INTO news_feeds (topic, url) VALUES (?1, ?2)", [.integer(category), .text(url.absoluteString)])
      let id = try self.rows("SELECT last_insert_rowid()") { $0.int64(0) }.first ?? 0
      added = try self.newsFeed(id: id)
    }
    guard let added else {
      throw Failure.noSuchNewsItem
    }
    return added
  }

  /// Has a feed from a backup checked by itself, from now on.
  func resumeNewsFeed(_ feed: Int64) throws {
    try self.run("UPDATE news_feeds SET paused = 0 WHERE id = ?1", [.integer(feed)])
  }

  /// Takes a feed away, keeping what came from it, and what was seen of it, in case it's given
  /// back.
  func removeNewsFeed(_ feed: Int64) throws {
    try self.run("DELETE FROM news_feeds WHERE id = ?1", [.integer(feed)])
  }

  /// Notes that a feed at `url` was checked, why it didn't work, when it didn't, and when it's due
  /// again, keeping what to ask it with. Nothing's noted for one that's been taken away since.
  func noteNewsFeedChecked(_ feed: Int64, url: URL, at date: Date, problem: String?, timing: FeedTiming) throws {
    try self.run(
      "UPDATE news_feeds SET checked = ?3, problem = ?4, due = ?5, opened_due = ?6, failures = ?7, feed_wait = ?8 WHERE id = ?1 AND url = ?2",
      [.integer(feed), .text(url.absoluteString), .double(date.timeIntervalSince1970), problem.map(Value.text) ?? .null] + timing.values
    )
  }

  /// An entry of a feed, ready to go in as an article: what it's known by, and its parts.
  struct FeedArticle: Sendable {
    let identity: Data
    let title: HotlineServerText.Said
    let poster: String
    let posted: Date
    let body: HotlineServerText.Said
  }

  /// Puts what's new of a feed in its category, oldest first, as threads, each kept as seen, and
  /// notes what the feed said of itself, and when it's due again, all at once, unless the feed's
  /// been taken away since. When the category's as full as a server keeps them, the rest wait,
  /// unseen, and what to ask the feed with isn't kept, so it's all fetched again next time. Gives
  /// back how many went in, and whether any didn't fit.
  func importNewsFeed(_ feed: Int64, into category: Int64, url: URL, articles: [FeedArticle], title: String?, etag: String?, lastModified: String?, at date: Date, timing: FeedTiming) throws -> (added: Int, full: Bool) {
    var added = 0
    var full = false
    try self.transaction {
      guard let current = try self.newsFeed(id: feed), current.topic == category, current.url.absoluteString == url.absoluteString else {
        return
      }
      var count = try self.countNewsArticles(in: category)
      for article in articles {
        guard try self.rows("SELECT 1 FROM news_feed_seen WHERE topic = ?1 AND identity = ?2", [.integer(category), .blob(article.identity)], { $0.int(0) }).isEmpty else {
          continue
        }
        guard count < HotlineServer.newsArticlesPerCategory else {
          full = true
          break
        }
        _ = try self.writeNewsArticle(in: category, replyingTo: 0, title: article.title, poster: article.poster, login: nil, address: nil, flags: 0, body: article.body, at: article.posted)
        try self.run("INSERT OR IGNORE INTO news_feed_seen (topic, identity) VALUES (?1, ?2)", [.integer(category), .blob(article.identity)])
        count += 1
        added += 1
      }
      if full {
        try self.run(
          "UPDATE news_feeds SET title = ?2, checked = ?3, problem = ?4, due = ?5, opened_due = ?6, failures = ?7, feed_wait = ?8 WHERE id = ?1",
          [.integer(feed), title.map(Value.text) ?? .null, .double(date.timeIntervalSince1970), .text(Self.feedFull)] + timing.values
        )
      } else {
        try self.run(
          "UPDATE news_feeds SET title = ?2, etag = ?3, last_modified = ?4, checked = ?5, problem = NULL, due = ?6, opened_due = ?7, failures = ?8, feed_wait = ?9 WHERE id = ?1",
          [.integer(feed), title.map(Value.text) ?? .null, etag.map(Value.text) ?? .null, lastModified.map(Value.text) ?? .null, .double(date.timeIntervalSince1970)] + timing.values
        )
      }
    }
    return (added, full)
  }

  /// Why a feed's newest entries are waiting.
  static let feedFull = "This topic has as many articles as a server keeps. Delete some to make room for the rest."

  /// Puts what entries of a category's feeds say now in place of what they said as they came in,
  /// for those still there: each found by its title and when it was posted, as a thread that came
  /// from a feed, with no login or address, when there's just one. Replies stay as they are, and
  /// those that were deleted stay deleted. Gives back how many changed.
  func refreshNewsArticles(in category: Int64, from articles: [FeedArticle]) throws -> Int {
    var changed = 0
    try self.transaction {
      for article in articles {
        let found = try self.rows(
          "SELECT number, body FROM news_articles WHERE topic = ?1 AND parent = 0 AND login IS NULL AND address IS NULL AND posted = ?2 AND title = ?3",
          [.integer(category), .double(article.posted.timeIntervalSince1970), .text(article.title.text)]
        ) { row in
          (number: row.int64(0), body: row.text(1) ?? "")
        }
        guard found.count == 1, let match = found.first, match.body != article.body.text else {
          continue
        }
        try self.run(
          "UPDATE news_articles SET poster = ?3, body = ?4, body_original = NULL, original_encoding = NULL, size = ?5 WHERE topic = ?1 AND number = ?2",
          [.integer(category), .integer(match.number), .text(article.poster), .text(article.body.text), .integer(Int64(article.body.text.utf8.count))]
        )
        changed += 1
      }
    }
    if changed > 0 {
      self.newsVersion &+= 1
    }
    return changed
  }

  private static func newsFeed(from row: Row) -> HotlineServerNewsFeed? {
    guard let url = URL(string: row.text(2) ?? "") else {
      return nil
    }
    return HotlineServerNewsFeed(
      id: row.int64(0), topic: row.int64(1), url: url, title: row.text(3),
      checked: row.optionalDouble(4).map { Date(timeIntervalSince1970: $0) }, problem: row.text(5), isPaused: row.int(6) != 0
    )
  }

  // MARK: -

  /// What names are told apart by, in one bundle: the same however they're typed, in any case.
  static func newsKey(for name: String) -> String {
    HotlineServerAccount.key(for: name)
  }

  private static let newsItemSelect = """
    SELECT n.id, n.parent, n.kind, n.name, n.guid, n.posts, n.deletes,
      CASE n.kind WHEN 2 THEN (SELECT COUNT(*) FROM news_items c WHERE c.parent = n.id) ELSE (SELECT COUNT(*) FROM news_articles a WHERE a.topic = n.id) END,
      (SELECT COUNT(*) FROM news_feeds f WHERE f.topic = n.id),
      EXISTS (SELECT 1 FROM news_feeds f WHERE f.topic = n.id AND (f.problem IS NOT NULL OR f.paused != 0)),
      n.only_admins_start_threads
    FROM news_items n
    """

  private static func newsItem(from row: Row) -> HotlineServerNewsItem? {
    guard let kind = HotlineServerNewsItem.Kind(rawValue: row.int64(2)) else {
      return nil
    }
    return HotlineServerNewsItem(
      id: row.int64(0), parent: row.int64(1), kind: kind, name: row.text(3) ?? "", count: row.int(7),
      guid: row.blob(4) ?? Data(count: 16), posts: row.int64(5), deletes: row.int64(6), feeds: row.int(8), hasFeedProblem: row.int(9) != 0,
      onlyAdminsStartThreads: row.int(10) != 0
    )
  }
}

// MARK: - From Elsewhere

extension HotlineServerDatabase {
  /// A bundle or category read from another server's database, by the number it had there.
  struct NewsItemCopy: Sendable {
    let id: Int64
    let parent: Int64
    let kind: HotlineServerNewsItem.Kind
    let name: String
    let guid: Data
    let posts: Int64
    let deletes: Int64
    let nextArticle: Int64
    /// Where it was among what was beside it, or 0 from a server that kept them by name.
    let position: Int64
    /// Whether only admins started threads in it, as a category.
    let onlyAdminsStartThreads: Bool
  }

  /// An article read from another server's database, in the category it had there.
  struct NewsArticleCopy: Sendable {
    let category: Int64
    let article: HotlineServerNewsArticle
  }

  /// The most of what articles say that's read from another server, in all, in bytes.
  static let newsCopyBudget = 256 * 1024 * 1024

  /// News from another server's database, as a server would have kept it: bundles and categories
  /// that are in bundles, no deeper, fewer and with names no longer than a server keeps, one of a
  /// name in each, and their categories' articles, tidied, numbered as they were, each replying
  /// only to an earlier one there. Anything there twice, as no server would have it, isn't kept.
  static func untrustedNews(from db: OpaquePointer, tables: Set<String>) throws -> (items: [NewsItemCopy], articles: [NewsArticleCopy]) {
    guard tables.contains("news_items") else {
      return ([], [])
    }
    // Where each was among the others, from a server that arranged them.
    let columns = Set(try Self.select("SELECT name FROM pragma_table_info('news_items')", on: db) { $0.text(0) }.compactMap { $0 })
    let position = columns.contains("position") ? "position" : "0"
    let onlyAdmins = columns.contains("only_admins_start_threads") ? "only_admins_start_threads" : "0"
    let read = try Self.select("SELECT id, parent, kind, name, guid, posts, deletes, next_article, \(position), \(onlyAdmins) FROM news_items ORDER BY id LIMIT \(HotlineServer.newsItemsLimit * 2)", on: db) { row -> NewsItemCopy? in
      guard let kind = HotlineServerNewsItem.Kind(rawValue: row.int64(2)), row.int64(0) > 0 else {
        return nil
      }
      let name = HotlineServerText.name(row.text(3) ?? "", limit: (characters: HotlineServer.newsNameLimit, bytes: HotlineServerNewsWire.stringLimit))
      guard !name.isEmpty else {
        return nil
      }
      let guid = row.blob(4).flatMap { $0.count == 16 ? $0 : nil } ?? Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
      return NewsItemCopy(
        id: row.int64(0), parent: row.int64(1), kind: kind, name: name, guid: guid,
        posts: max(1, min(row.int64(5), Int64(UInt32.max))), deletes: max(1, min(row.int64(6), Int64(UInt32.max))),
        nextArticle: max(1, min(row.int64(7), Int64(UInt32.max))), position: row.int64(8),
        onlyAdminsStartThreads: kind == .category && row.int64(9) != 0
      )
    }.compactMap { $0 }
    let seen = Dictionary(read.map { ($0.id, 1) }, uniquingKeysWith: +)
    let rows = read.filter { seen[$0.id] == 1 }

    // Only what hangs from the top, through bundles, no deeper than a server goes, one of a name in
    // each, as many in each as a server keeps.
    let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    var kept: [NewsItemCopy] = []
    var depth: [Int64: Int] = [0: 0]
    var names: Set<String> = []
    var counts: [Int64: Int] = [:]
    var changed = true
    while changed {
      changed = false
      for item in rows where depth[item.id] == nil {
        guard let parentDepth = depth[item.parent],
              item.parent == 0 || byID[item.parent]?.kind == .bundle,
              parentDepth + 1 <= HotlineServer.newsDepthLimit,
              counts[item.parent, default: 0] < HotlineServer.newsItemsPerBundle,
              names.insert("\(item.parent)/\(Self.newsKey(for: item.name))").inserted else {
          continue
        }
        kept.append(item)
        depth[item.id] = parentDepth + 1
        counts[item.parent, default: 0] += 1
        changed = true
      }
    }

    var articles: [NewsArticleCopy] = []
    guard tables.contains("news_articles") else {
      return (kept, [])
    }
    var budget = Self.newsCopyBudget
    for category in kept where category.kind == .category {
      let rows = try Self.select(
        "SELECT number, parent, title, title_original, original_encoding, poster, login, address, posted, flags, body, body_original FROM news_articles WHERE topic = ?1 AND number BETWEEN 1 AND 4294967295 ORDER BY number LIMIT \(HotlineServer.newsArticlesPerCategory)",
        on: db, values: [.integer(category.id)]
      ) { row in
        Self.untrustedArticle(from: row)
      }
      var numbers = Set<Int64>()
      for article in rows.compactMap({ $0 }) where numbers.insert(article.number).inserted {
        budget -= (article.body?.original?.count ?? article.body?.text.utf8.count ?? 0) + article.title.text.utf8.count
        guard budget >= 0 else {
          return (kept, articles)
        }
        // A reply only to an earlier article there, as a server would have numbered it.
        let parent = article.parent < article.number && numbers.contains(article.parent) ? article.parent : 0
        articles.append(NewsArticleCopy(category: category.id, article: HotlineServerNewsArticle(
          number: article.number, parent: parent, title: article.title, poster: article.poster, login: article.login,
          address: article.address, posted: article.posted, flags: article.flags, body: article.body, size: 0
        )))
      }
    }
    return (kept, articles)
  }

  /// An article as a server would have kept it, from a row of one that came from elsewhere, or
  /// nil for one no server could have. What it says is read again from a classic client's bytes,
  /// when there are some, so what classic clients are sent is what the host is shown.
  private static func untrustedArticle(from row: Row) -> HotlineServerNewsArticle? {
    let posted = row.double(8)
    guard posted.isFinite, posted > 0, posted < 7_258_118_400 else {
      return nil
    }
    let encoding: HotlineTextEncoding = row.optionalInt64(4) == 2 ? .shiftJIS : .macOSRoman
    func said(text: String?, original: Data?, limit: Int) -> HotlineServerText.Said {
      if let original {
        let bytes = Array(original.prefix(limit))
        return HotlineServerText.Said(text: HotlineServerText.decode(bytes, in: encoding, isSure: true), original: bytes, in: encoding)
      }
      return HotlineServerText.Said(String((text ?? "").prefix(limit)))
    }
    let title = HotlineServerText.fitting(
      HotlineServerText.name(said(text: row.text(2), original: row.blob(3), limit: 1_024), limit: (characters: 255, bytes: 1_024)),
      characters: 255, bytes: HotlineServerNewsWire.stringLimit
    )
    let body = HotlineServerText.text(said(text: row.text(10), original: row.blob(11), limit: HotlineServer.newsArticleLimit), limit: HotlineServer.newsArticleLimit)
    guard !body.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return nil
    }
    return HotlineServerNewsArticle(
      number: row.int64(0), parent: max(0, row.int64(1)), title: title,
      poster: HotlineServerText.name(row.text(5) ?? ""), login: row.text(6).map { HotlineServerText.name($0) },
      address: row.text(7).map { HotlineServerText.name($0) }, posted: Date(timeIntervalSince1970: posted),
      flags: row.int64(9) & 0xFFFF_FFFF, body: body, size: 0
    )
  }

  /// A category's feed read from another server's database, by the number the category had there.
  struct NewsFeedCopy: Sendable {
    let category: Int64
    let url: URL
    let title: String?
  }

  /// What was taken from a category's feeds, on another server, by the number the category had
  /// there.
  struct NewsFeedSeenCopy: Sendable {
    let category: Int64
    let identity: Data
  }

  /// The most of what was taken from feeds that's read from another server.
  static let newsFeedSeenKept = 100_000

  /// The feeds of categories that were kept from another server's database, at web addresses
  /// with no name or password in them, no more of them than a topic, and a server, takes, and
  /// what was taken from them, as hashes.
  static func untrustedNewsFeeds(from db: OpaquePointer, tables: Set<String>, items: [NewsItemCopy]) throws -> (feeds: [NewsFeedCopy], seen: [NewsFeedSeenCopy]) {
    let categories = Set(items.filter { $0.kind == .category }.map(\.id))
    var feeds: [NewsFeedCopy] = []
    if tables.contains("news_feeds") {
      // In the order each topic was given them, by the number each row had, from a server that
      // gave a topic one feed, or more.
      let read = try Self.select("SELECT topic, url, title FROM news_feeds ORDER BY topic, rowid LIMIT \(HotlineServer.newsFeedsLimit * 4)", on: db) { row -> NewsFeedCopy? in
        guard categories.contains(row.int64(0)), let url = HotlineServerFeeds.feedAddress(String((row.text(1) ?? "").prefix(HotlineServerFeeds.addressLimit))) else {
          return nil
        }
        let title = row.text(2).map { HotlineServerText.name($0, limit: (characters: 255, bytes: 1_024)) }
        return NewsFeedCopy(category: row.int64(0), url: url, title: title?.isEmpty == false ? title : nil)
      }.compactMap { $0 }
      var each: [Int64: Set<String>] = [:]
      for feed in read where feeds.count < HotlineServer.newsFeedsLimit {
        guard each[feed.category, default: []].count < HotlineServer.newsFeedsPerTopic, each[feed.category, default: []].insert(feed.url.absoluteString).inserted else {
          continue
        }
        feeds.append(feed)
      }
    }
    var seen: [NewsFeedSeenCopy] = []
    if tables.contains("news_feed_seen") {
      seen = try Self.select("SELECT topic, identity FROM news_feed_seen LIMIT \(Self.newsFeedSeenKept)", on: db) { row -> NewsFeedSeenCopy? in
        guard categories.contains(row.int64(0)), let identity = row.blob(1), identity.count == 32 else {
          return nil
        }
        return NewsFeedSeenCopy(category: row.int64(0), identity: identity)
      }.compactMap { $0 }
    }
    return (feeds, seen)
  }

  /// Puts news from another server in place of this one's, in a transaction already going: its
  /// bundles and categories, numbered anew, with their articles, numbered as they were, so what
  /// people have read is still read, and their feeds, with what was taken from them, waiting for
  /// the host to check them, as the host didn't choose them.
  func writeNews(_ items: [NewsItemCopy], _ articles: [NewsArticleCopy], feeds: [NewsFeedCopy] = [], seen: [NewsFeedSeenCopy] = []) throws {
    self.newsVersion &+= 1
    guard !items.isEmpty else {
      return
    }
    try self.run("DELETE FROM news_items")
    let highest = articles.reduce(into: [Int64: Int64]()) { highest, copy in
      highest[copy.category] = max(highest[copy.category] ?? 0, copy.article.number)
    }
    var ids: [Int64: Int64] = [0: 0]
    // Parents before what's in them, as they were kept, each where it was among the others, or
    // by name, from a server that kept them that way.
    var beside: [Int64: [NewsItemCopy]] = [:]
    for item in items {
      beside[item.parent, default: []].append(item)
    }
    var positions: [Int64: Int64] = [:]
    for (_, those) in beside {
      let arranged = those.sorted { first, second in
        if first.position != second.position {
          return first.position < second.position
        }
        switch first.name.localizedCaseInsensitiveCompare(second.name) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return first.id < second.id
        }
      }
      for (position, item) in arranged.enumerated() {
        positions[item.id] = Int64(position)
      }
    }
    for item in items {
      guard let parent = ids[item.parent] else {
        continue
      }
      let made = try self.writeNewsItem(item.kind, named: item.name, in: parent, position: positions[item.id] ?? 0, at: .now)
      ids[item.id] = made.id
      try self.run(
        "UPDATE news_items SET guid = ?2, posts = ?3, deletes = ?4, next_article = ?5, only_admins_start_threads = ?6 WHERE id = ?1",
        [.integer(made.id), .blob(item.guid), .integer(item.posts), .integer(item.deletes), .integer(max(item.nextArticle, (highest[item.id] ?? 0) + 1)), .integer(item.onlyAdminsStartThreads ? 1 : 0)]
      )
    }
    for copy in articles {
      guard let category = ids[copy.category], let body = copy.article.body else {
        continue
      }
      let article = copy.article
      try self.insertNewsArticle(
        in: category, number: article.number, parent: article.parent, title: article.title, poster: article.poster,
        login: article.login, address: article.address, posted: article.posted, flags: article.flags, body: body
      )
    }
    for feed in feeds {
      guard let category = ids[feed.category] else {
        continue
      }
      try self.run("INSERT OR IGNORE INTO news_feeds (topic, url, title, paused) VALUES (?1, ?2, ?3, 1)", [.integer(category), .text(feed.url.absoluteString), feed.title.map(Value.text) ?? .null])
    }
    for copy in seen {
      guard let category = ids[copy.category] else {
        continue
      }
      try self.run("INSERT OR IGNORE INTO news_feed_seen (topic, identity) VALUES (?1, ?2)", [.integer(category), .blob(copy.identity)])
    }
  }
}
#endif
