import Foundation
import Testing
@testable import Hotline

/// The News page in Settings: how much there is, as its row says, and taking posts off the board,
/// one at a time or all at once, as the host can and nothing else can.
@MainActor
struct HostNewsTests {
  @Test func theSummarySaysHowMuchThereIsAndPostsCanBeTakenOff() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }

    await host.countNews()
    #expect(host.newsSummary == "No board posts, 1 topic")
    let server = try await host.prepare()
    for text in ["First", "Second", "Third"] {
      _ = try await server.database.addBoardPost(name: "Ada", login: nil, address: nil, said: HotlineServerText.Said(text))
    }
    await host.countNews()
    #expect(host.newsSummary == "3 board posts, 1 topic")

    let posts = await host.boardPosts(limit: 2)
    #expect(posts.map(\.text) == ["Third", "Second"])
    let version = host.activityVersion
    try await host.deleteBoardPost(try #require(posts.last))
    #expect(host.newsSummary == "2 board posts, 1 topic")
    #expect(host.activityVersion != version)
    try await host.clearBoard()
    #expect(host.newsSummary == "No board posts, 1 topic")

    let activity = try await server.database.activity(of: nil, limit: 10)
    #expect(activity.contains { $0.kind == .boardPostDeleted && $0.parts == ["Ada", "Second"] })
    #expect(activity.contains { $0.kind == .boardCleared && $0.count == 2 })
    await host.closeForTesting()
  }
}
