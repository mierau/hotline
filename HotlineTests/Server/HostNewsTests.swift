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
    #expect(host.boardSummary == "No posts yet")
    #expect(host.newsSummary == "No board posts, 1 topic")
    let server = try await host.prepare()
    for text in ["First", "Second", "Third"] {
      _ = try await server.database.addBoardPost(name: "Ada", login: nil, address: nil, said: HotlineServerText.Said(text))
    }
    await host.countNews()
    #expect(host.boardSummary == "3 posts")
    #expect(host.newsSummary == "3 board posts, 1 topic")

    let posts = await host.boardPosts(limit: 2)
    #expect(posts.map(\.text) == ["Third", "Second"])
    let version = host.activityVersion
    try await host.deleteBoardPost(try #require(posts.last))
    #expect(host.boardSummary == "2 posts")
    #expect(host.newsSummary == "2 board posts, 1 topic")
    #expect(host.activityVersion != version)
    try await host.clearBoard()
    #expect(host.boardSummary == "No posts yet")
    #expect(host.newsSummary == "No board posts, 1 topic")
    host.update { $0.hasMessageBoard = false }
    #expect(host.boardSummary == "Off")

    let activity = try await server.database.activity(of: nil, limit: 10)
    #expect(activity.contains { $0.kind == .boardPostDeleted && $0.parts == ["Ada", "Second"] })
    #expect(activity.contains { $0.kind == .boardCleared && $0.count == 2 })
    await host.closeForTesting()
  }

  @Test func theBoardPageSavesAPostAsItsWrittenAndReadsAPageAtATime() async throws {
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
    let server = try await host.prepare()
    for text in ["First", "Second", "Third"] {
      _ = try await server.database.addBoardPost(name: "Ada", login: nil, address: nil, said: HotlineServerText.Said(text))
    }

    // Read a page at a time, the newest first.
    let posts = await host.boardPosts(limit: 2)
    #expect(posts.map(\.text) == ["Third", "Second"])
    #expect(await host.boardPosts(limit: 2, before: posts.last?.id).map(\.text) == ["First"])

    // Saved as it's written, over and over, it's one change in the activity, saying what it says now.
    let version = host.activityVersion
    _ = try await host.editBoardPost(posts[0], text: "Third, fix")
    let saved = try #require(try await host.editBoardPost(posts[0], text: "Third, fixed"))
    #expect(saved.text == "Third, fixed")
    #expect(saved.id == posts[0].id)
    #expect(host.activityVersion != version)
    try await host.deleteBoardPost(posts[1])
    #expect(await host.boardPosts(limit: 10).map(\.text) == ["Third, fixed", "First"])
    await host.countNews()
    #expect(host.boardSummary == "2 posts")
    await #expect(throws: HotlineServer.BoardEditFailure.empty) {
      _ = try await host.editBoardPost(saved, text: " ")
    }

    // Banning whoever posted from elsewhere takes all of theirs off; this Mac's can't be banned.
    let spam = try await server.database.addBoardPost(name: "Spammer", login: nil, address: "203.0.113.9", said: HotlineServerText.Said("Buy now"))
    _ = try await server.database.addBoardPost(name: "Spammer", login: nil, address: "203.0.113.9", said: HotlineServerText.Said("Buy again"))
    let mine = try await server.database.addBoardPost(name: "Host", login: nil, address: "127.0.0.1", said: HotlineServerText.Said("Welcome"))
    #expect(!mine.canBeBanned)
    try await host.banPoster(of: spam, permanently: true)
    #expect(await host.boardPosts(limit: 10).map(\.text) == ["Welcome", "Third, fixed", "First"])
    #expect(try await server.database.bans().contains { $0.address == "203.0.113.9" })

    let activity = try await server.database.activity(of: nil, limit: 10)
    let edits = activity.filter { $0.kind == .boardPostEdited }
    #expect(edits.count == 1)
    #expect(edits.first?.parts == ["Ada", "Third, fixed"])
    #expect(edits.first?.count == 2)
    #expect(activity.contains { $0.kind == .boardPostDeleted && $0.parts == ["Ada", "Second"] })
    await host.closeForTesting()
  }

  @Test func theHostPostsToTheBoardAsTheirServer() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.name = "Rusty Modem"
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    let server = try await host.prepare()

    // With no name typed, it's the server's.
    let version = host.activityVersion
    try await host.postToBoard("Welcome, everyone.", as: "")
    let posts = await host.boardPosts(limit: 10)
    #expect(posts.map(\.name) == ["Rusty Modem"])
    #expect(posts.map(\.text) == ["Welcome, everyone."])
    #expect(host.boardSummary == "1 post")
    #expect(host.activityVersion != version)
    #expect(host.boardPostName == "")
    await #expect(throws: HotlineServer.BoardEditFailure.empty) {
      try await host.postToBoard(" \n ", as: "Sysop")
    }
    // Not posted, the name isn't kept.
    #expect(host.boardPostName == "")

    // Another name, typed, is what it's from, and kept for the next.
    try await host.postToBoard("Back at nine.", as: " Sysop ")
    #expect(await host.boardPosts(limit: 1).first?.name == "Sysop")
    #expect(host.boardPostName == "Sysop")
    // The server's own, typed, is kept as the server's, so it follows the server's as it's renamed.
    try await host.postToBoard("Hi", as: "Rusty Modem")
    #expect(host.boardPostName == "")
    // A blank name is the server's own.
    #expect(try await server.postToBoard("Hi again", as: "  ").name == "Rusty Modem")
    await host.closeForTesting()
  }

}
