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

  /// The board's newest posts, as many as `limit`, the newest first.
  func boardPosts(limit: Int) async -> [HotlineServerBoardPost] {
    guard let server = try? await self.prepare() else {
      return []
    }
    return (try? await server.database.boardPosts(limit: limit)) ?? []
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
