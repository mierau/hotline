#if os(macOS)
import SwiftUI

/// Your server's message board and news, as Settings shows them: how much there is, the board's
/// posts, to take off any that shouldn't be there, and the way into news, as its admin.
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

  /// How much there is, as the News row says it: "12 board posts, 3 topics".
  var newsSummary: String {
    guard let counts = self.newsCounts else {
      return "Message board and news"
    }
    let posts = switch counts.posts {
    case 0: "No board posts"
    case 1: "1 board post"
    default: "\(counts.posts.formatted()) board posts"
    }
    let topics = counts.topics == 1 ? "1 topic" : "\(counts.topics.formatted()) topics"
    return "\(posts), \(topics)"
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

  /// Bans whoever made `post`, by where they posted it from, for good or until the server stops,
  /// disconnecting them if they're on, and takes everything they posted off the board. This Mac
  /// can't be banned.
  func banPoster(of post: HotlineServerBoardPost, permanently: Bool) async throws {
    guard post.canBeBanned, let address = post.address, let visitor = post.visitor else {
      return
    }
    let server = try await self.prepare()
    await server.ban(visitor: visitor, address: address, name: post.name.isEmpty ? nil : post.name, permanently: permanently)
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

  /// Opens your server's window on its news, logged in as its admin, where topics are made,
  /// deleted and moderated, or nothing while it's off.
  func openNews(with openWindow: OpenWindowAction) {
    Task {
      guard var server = await self.adminServer() else {
        return
      }
      server.initialSection = .news
      openWindow(id: "server", value: server)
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
