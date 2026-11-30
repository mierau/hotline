#if os(macOS)
import SwiftUI

/// Your server's message board and news, as Settings shows them: how much there is, the board's
/// posts, to take off any that shouldn't be there, and everything in the news, to tidy.
extension ServerHost {
  /// How many posts the board has, and topics and articles the news has.
  struct NewsCounts: Equatable {
    var posts: Int
    var topics: Int
    var articles: Int
  }

  /// Counts the board's posts, and the news' topics and articles, for showing.
  func countNews() async {
    guard let server = try? await self.prepare() else {
      return
    }
    let posts = (try? await server.database.countBoardPosts()) ?? 0
    let news = try? await server.database.newsCounts()
    let counts = NewsCounts(posts: posts, topics: news?.categories ?? 0, articles: news?.articles ?? 0)
    if counts != self.newsCounts {
      self.newsCounts = counts
    }
  }

  /// Whether it's on, and how many posts there are, as the Message Board row says it: "12 posts".
  var boardSummary: String {
    guard self.configuration.hasMessageBoard else {
      return "Off"
    }
    guard let posts = self.newsCounts?.posts else {
      return "Posts"
    }
    return switch posts {
    case 0: "No posts yet"
    case 1: "1 post"
    default: "\(posts.formatted()) posts"
    }
  }

  /// Whether it's on, and how much news there is, as the News row says it: "3 topics, 12 articles".
  var newsSummary: String {
    guard self.configuration.hasNews else {
      return "Off"
    }
    guard let counts = self.newsCounts else {
      return "Topics and articles"
    }
    let topics = counts.topics == 1 ? "1 topic" : "\(counts.topics.formatted()) topics"
    let articles = switch counts.articles {
    case 0: "no articles"
    case 1: "1 article"
    default: "\(counts.articles.formatted()) articles"
    }
    return "\(topics), \(articles)"
  }

  /// The board's posts, the newest first, as many as `limit`, from before the post `before`, for
  /// reading a page at a time.
  func boardPosts(limit: Int, before: Int64? = nil) async -> [HotlineServerBoardPost] {
    guard let server = try? await self.prepare() else {
      return []
    }
    return (try? await server.database.boardPosts(limit: limit, before: before)) ?? []
  }

  /// Posts to the board from Settings' message board, under `name`, or your server's own name if
  /// that's blank, keeping the name for your next post.
  func postToBoard(_ text: String, as name: String) async throws {
    let server = try await self.prepare()
    try await server.postToBoard(text, as: name)
    self.rememberBoardPostName(name)
    await self.noteNewsChanged(on: server)
  }

  /// Changes what a post says, giving it back as it is now, or nil if it's no longer on the board.
  func editBoardPost(_ post: HotlineServerBoardPost, text: String) async throws -> HotlineServerBoardPost? {
    let server = try await self.prepare()
    let edited = try await server.editBoardPost(post, text: text)
    await self.noteNewsChanged(on: server)
    return edited
  }

  /// Hides a post from everyone, keeping it here, or shows it again, giving it back as it is now,
  /// or nil if it's no longer on the board.
  func hideBoardPost(_ post: HotlineServerBoardPost, _ hidden: Bool) async throws -> HotlineServerBoardPost? {
    let server = try await self.prepare()
    let changed = try await server.hideBoardPost(post, hidden)
    await self.noteNewsChanged(on: server)
    return changed
  }

  /// Bans whoever made `post`, by where they posted it from, for `length`, or for good without
  /// one, for `reason`, disconnecting them if they're on, and takes everything they posted off the
  /// board. This Mac can't be banned.
  func banPoster(of post: HotlineServerBoardPost, for length: Duration?, reason: String? = nil) async throws {
    guard post.canBeBanned, let address = post.address, let visitor = post.visitor else {
      return
    }
    let server = try await self.prepare()
    await server.ban(visitor: visitor, address: address, name: post.name.isEmpty ? nil : post.name, for: length, reason: reason)
    do {
      try await server.deleteBoardPosts(by: visitor)
    } catch {
      await self.noteNewsChanged(on: server)
      throw error
    }
    await self.noteNewsChanged(on: server)
  }

  /// Takes a post off the board.
  func deleteBoardPost(_ post: HotlineServerBoardPost) async throws {
    let server = try await self.prepare()
    try await server.deleteBoardPost(post)
    await self.noteNewsChanged(on: server)
  }

  /// Takes every post off the board.
  func clearBoard() async throws {
    let server = try await self.prepare()
    try await server.clearBoard()
    await self.noteNewsChanged(on: server)
  }

  // MARK: - News

  /// What's in a category, or at the top for 0, in the order you've arranged it, for the News
  /// page's browser.
  func newsItems(in parent: Int64) async -> [HotlineServerNewsItem] {
    guard let server = try? await self.prepare() else {
      return []
    }
    return (try? await server.database.newsItems(in: parent)) ?? []
  }

  /// A topic's articles, by number, without what they say.
  func newsArticles(in topic: Int64) async -> [HotlineServerNewsArticle] {
    guard let server = try? await self.prepare() else {
      return []
    }
    return (try? await server.database.newsArticles(in: topic)) ?? []
  }

  /// An article, with what it says.
  func newsArticle(in topic: Int64, number: Int64) async -> HotlineServerNewsArticle? {
    guard let server = try? await self.prepare() else {
      return nil
    }
    return try? await server.database.newsArticle(in: topic, number: number)
  }

  /// Every category, with the names on the way to it, for moving things into.
  func newsCategories() async -> [(id: Int64, path: [String])] {
    guard let server = try? await self.prepare() else {
      return []
    }
    return (try? await server.database.newsBundles()) ?? []
  }

  /// Makes a category, which the protocol calls a bundle, or a topic, in a category, or at the
  /// top for 0, at `index` among what's there, or after it all for nil.
  @discardableResult
  func makeNewsItem(_ kind: HotlineServerNewsItem.Kind, named name: String, in parent: Int64, at index: Int? = nil) async throws -> HotlineServerNewsItem {
    return try await self.changingNews { server in
      try await server.makeNewsItem(kind, named: name, in: parent, at: index)
    }
  }

  /// Renames a category or topic.
  @discardableResult
  func renameNewsItem(_ item: HotlineServerNewsItem, to name: String) async throws -> HotlineServerNewsItem {
    return try await self.changingNews { server in
      try await server.renameNewsItem(item, to: name)
    }
  }

  /// Moves categories and topics, with everything in them, into a category, or to the top for 0,
  /// after what's there, or at `index` among what's there that isn't being moved.
  func moveNewsItems(_ items: [HotlineServerNewsItem], into parent: Int64, at index: Int? = nil) async throws {
    try await self.changingNews { server in
      try await server.moveNewsItems(items, into: parent, at: index)
    }
  }

  /// Has only admins start threads in a topic, with everyone else replying, or everyone who can
  /// post, and gives it back as it is now.
  @discardableResult
  func setOnlyAdminsStartThreads(_ only: Bool, in topic: HotlineServerNewsItem) async throws -> HotlineServerNewsItem {
    return try await self.changingNews { server in
      try await server.setOnlyAdminsStartThreads(only, in: topic)
    }
  }

  /// Puts what's in a category, or at the top for 0, in order by name.
  func sortNewsItems(in parent: Int64) async throws {
    try await self.changingNews { server in
      try await server.sortNewsItems(in: parent)
    }
  }

  /// Deletes categories and topics, with everything in them.
  func deleteNewsItems(_ items: [HotlineServerNewsItem]) async throws {
    try await self.changingNews { server in
      try await server.deleteNewsItems(items)
    }
  }

  /// Deletes articles, each with its replies.
  func deleteNewsArticles(_ articles: [(topic: Int64, number: Int64)]) async throws {
    try await self.changingNews { server in
      try await server.deleteNewsArticles(articles)
    }
  }

  /// A topic's feeds, in the order they were given it.
  func newsFeeds(for topic: Int64) async -> [HotlineServerNewsFeed] {
    guard let server = try? await self.prepare() else {
      return []
    }
    return (try? await server.newsFeeds(for: topic)) ?? []
  }

  /// Gives a topic a feed, by the address typed, once it's been read, putting in what's there.
  @discardableResult
  func addNewsFeed(_ address: String, to topic: HotlineServerNewsItem) async throws -> HotlineServerNewsFeed {
    return try await self.changingNews { server in
      try await server.addNewsFeed(address, to: topic)
    }
  }

  /// Takes a feed away from its topic, keeping what came from it.
  func removeNewsFeed(_ feed: HotlineServerNewsFeed) async throws {
    try await self.changingNews { server in
      try await server.removeNewsFeed(feed)
    }
  }

  /// Checks a feed now, putting in what's new, and says how many came in.
  @discardableResult
  func checkNewsFeed(_ feed: HotlineServerNewsFeed) async throws -> Int {
    return try await self.changingNews { server in
      try await server.checkNewsFeed(feed)
    }
  }

  /// Checks every feed of a topic now, putting in what's new, and says how many came in.
  @discardableResult
  func checkNewsFeeds(in topic: Int64) async throws -> Int {
    return try await self.changingNews { server in
      try await server.checkNewsFeeds(in: topic)
    }
  }

  /// Changes the news, then notes what changed, whether or not all of it could be.
  private func changingNews<Result>(_ change: (HotlineServer) async throws -> Result) async throws -> Result {
    let server = try await self.prepare()
    do {
      let result = try await change(server)
      await self.noteNewsChanged(on: server)
      return result
    } catch {
      await self.noteNewsChanged(on: server)
      throw error
    }
  }

  /// Counts again, and writes what the host did to the activity, for the Activity window.
  private func noteNewsChanged(on server: HotlineServer) async {
    await server.writeActivity()
    self.activityChanged()
    await self.countNews()
  }
}
#endif
