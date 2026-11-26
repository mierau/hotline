import Foundation
import Testing
@testable import Hotline

/// Swearing and slurs, hidden from everyone while the host has the server hide them: in chat,
/// private messages and names as they're passed on, and in the board's posts and news's articles
/// as they're read, while what's kept stays as it was written.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerWordsTests {
  /// A word that shouldn't be written out here, from ROT13.
  static func decoded(_ rot13: String) -> String {
    String(String.UnicodeScalarView(rot13.unicodeScalars.map { scalar in
      switch scalar {
      case "a"..."m": Unicode.Scalar(scalar.value + 13)!
      case "n"..."z": Unicode.Scalar(scalar.value - 13)!
      default: scalar
      }
    }))
  }

  @Test func chatIsHiddenForEveryoneWhileTheServerHidesThem() async throws {
    let local = try await LocalServer.start { $0.hidesOffensiveWords = true }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }

    try await ada.client.sendChat("well, shit. a classic")
    // As it comes back to whoever said it, and to a classic client.
    let line = try #require(await ada.events.first { if case .chatMessage(let text) = $0 { text } else { nil } })
    #expect(!line.contains("shit"))
    #expect(line.contains("Ada:  well, "))
    #expect(line.hasSuffix(". a classic"))
    let classic = try await mac.receive { $0.type == .chatMessage }
    let bytes = try #require(classic.getField(type: .data)?.data)
    let text = String(decoding: bytes, as: UTF8.self)
    #expect(!text.contains("shit"))
    #expect(text.hasSuffix(". a classic"))

    // Off, it's as it was said.
    var shown = local.configuration
    shown.hidesOffensiveWords = false
    try await local.server.update(shown)
    try await ada.client.sendChat("oh shit")
    #expect(await ada.events.first { if case .chatMessage(let text) = $0, text.hasSuffix("oh shit") { text } else { nil } } != nil)
  }

  @Test func namesAreHiddenAndShownAgainAsTheSwitchTurns() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let rude = try await local.connect(name: "Shithead")
    defer { Task { await rude.disconnect() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let rudeID = try await local.userID(of: "Shithead")
    #expect(try await ada.client.getUserList().contains { $0.name == "Shithead" })

    var hiding = local.configuration
    hiding.hidesOffensiveWords = true
    try await local.server.update(hiding)
    let hidden = try #require(await ada.events.first { if case .userChanged(let user) = $0, user.id == rudeID { user.name } else { nil } })
    #expect(hidden.count == "Shithead".count)
    #expect(!hidden.lowercased().contains("shit"))
    #expect(try await ada.client.getUserList().first { $0.id == rudeID }?.name == hidden)
    // The host still sees who they are.
    #expect(await local.server.people().contains { $0.name == "Shithead" })

    try await local.server.update(local.configuration)
    #expect(await ada.events.first { if case .userChanged(let user) = $0, user.id == rudeID, user.name == "Shithead" { true } else { nil } } == true)
  }

  @Test func boardPostsAreHiddenWhenReadButKeptAsWritten() async throws {
    let local = try await LocalServer.start { $0.hidesOffensiveWords = true }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }

    let slur = Self.decoded("snttbg")
    try await ada.client.postMessageBoard("what a load of bullshit, \(slur)")
    let notice = try #require(await ada.events.first { if case .newsPost(let text) = $0 { text } else { nil } })
    #expect(!notice.contains("bullshit"))
    #expect(!notice.contains(slur))
    #expect(notice.contains("••••••"))
    let board = try await ada.client.getMessageBoard()
    #expect(board.posts.count == 1)
    #expect(board.posts.allSatisfy { !$0.contains("bullshit") && !$0.contains(slur) })

    // A classic client gets the dots in Mac OS Roman.
    let read = try await mac.request(mac.transaction(.getMessageBoard))
    let bytes = try #require(read.getField(type: .data)?.data)
    #expect(Array(bytes).firstRange(of: [UInt8](repeating: 0xA5, count: 6)) != nil)
    #expect(String(decoding: bytes, as: UTF8.self).contains("bullshit") == false)

    // Kept as written, for the host.
    #expect(try await local.database.boardPosts().first?.text == "what a load of bullshit, \(slur)")
  }

  @Test func articlesAreHiddenWhenReadButKeptAsWritten() async throws {
    let local = try await LocalServer.start { $0.hidesOffensiveWords = true }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    try await ada.client.postNewsArticle(title: "Holy shit", text: "This is a dick move.", path: ["General"])
    let articles = try await ada.client.getNewsArticles(path: ["General"])
    #expect(articles.count == 1)
    #expect(articles.first?.title.hasPrefix("Holy ") == true)
    #expect(articles.first?.title.contains("shit") == false)
    let text = try #require(try await ada.client.getNewsArticle(id: 1, path: ["General"]))
    #expect(text.hasPrefix("This is a "))
    #expect(!text.contains("dick"))

    let general = try #require(try await local.database.newsItems(in: 0).first { $0.name == "General" })
    let kept = try #require(try await local.database.newsArticle(in: general.id, number: 1))
    #expect(kept.title.text == "Holy shit")
    #expect(kept.body?.text == "This is a dick move.")
  }

  @Test func privateMessagesAreHiddenForWhoeverGetsThem() async throws {
    let local = try await LocalServer.start { $0.hidesOffensiveWords = true }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let bea = try await local.connect(name: "Bea")
    defer { Task { await bea.disconnect() } }

    try await ada.client.sendInstantMessage("don't be a dick", to: try await local.userID(of: "Bea"))
    let message = try #require(await bea.events.first { if case .privateMessage(_, _, let message, _, _) = $0 { message } else { nil } })
    #expect(message.hasPrefix("don't be a "))
    #expect(!message.contains("dick"))
  }
}
