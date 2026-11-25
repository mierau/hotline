import Foundation
import Testing
@testable import Hotline

/// The message board: posts at the top, written as 1.9 writes them, sent on to everyone who can
/// read the board, and kept to what a field, and the server, allows.
@MainActor
struct ServerBoardTests {
  @Test func postsGoOnTopAsClassicServersWriteThem() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }

    try await ada.client.postMessageBoard("Hello\nthere")
    _ = await ada.events.first { if case .newsPost = $0 { true } else { nil } }
    #expect(try await Self.post(Array("Second".utf8), by: mac).errorCode == 0)

    let posts = try await local.database.boardPosts()
    #expect(posts.map(\.text) == ["Second", "Hello\nthere"])
    let board = try #require(try await mac.request(mac.transaction(.getMessageBoard)).getField(type: .data)?.data)
    let expected = Self.written(by: "Mac", at: posts[0].posted, saying: "Second") + Self.written(by: "Ada", at: posts[1].posted, saying: "Hello\rthere")
    #expect(Data(board) == expected)
    #expect(HotlineServerBoardPost.date(Self.date("2026-11-24 09:05")) == "Nov24 09:05")
  }

  @Test func postsGoToEveryoneWhoCanReadTheBoardTheirPosterToo() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    try await local.database.insert(HotlineServerAccount(login: "quiet", name: "Quiet", access: HotlineUserAccessOptions.guest.subtracting(.canReadMessageBoard)))
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let quiet = try await local.connect(name: "Quiet", login: "quiet")
    defer { Task { await quiet.disconnect() } }
    // A classic client still reading the agreement.
    let reading = try await RawClient.connect(to: local.port)
    _ = try await reading.handshake()
    _ = try await reading.logIn(version: 190, name: "Reader")
    defer { Task { await reading.close() } }

    try await ada.client.postMessageBoard("For readers")
    let sent = try #require(await ada.events.first { if case .newsPost(let text) = $0 { text } else { nil } })
    #expect(sent.contains("For readers"))
    #expect(await quiet.events.none { if case .newsPost = $0 { true } else { nil } })
    await #expect(throws: (any Error).self) {
      _ = try await reading.receive(within: .milliseconds(300)) { $0.type == .newMessage }
    }
    // Nor can they read it.
    await #expect(throws: HotlineClientError.self) {
      _ = try await quiet.client.getMessageBoard()
    }
  }

  @Test func aClassicPostReachesClassicClientsAsWrittenAndHotlineInUnicode() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }
    let other = try await RawClient.classic(to: local.port, named: Array("Other".utf8))
    defer { Task { await other.close() } }

    // "Café", then a line break, in Mac OS Roman.
    let cafe: [UInt8] = [0x43, 0x61, 0x66, 0x8E, 0x0D, 0x21]
    #expect(try await Self.post(cafe, by: mac).errorCode == 0)
    let notice = try await other.receive { $0.type == .newMessage }
    let bytes = try #require(notice.getField(type: .data)?.data)
    #expect(Array(bytes).firstRange(of: cafe) != nil)
    let unicode = try #require(await ada.events.first { if case .newsPost(let text) = $0 { text } else { nil } })
    #expect(unicode.contains("Café\r!"))
  }

  @Test func postsAreKeptToWhatTheServerTakes() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }

    var reply = try await Self.post([UInt8](repeating: 0x41, count: HotlineServer.boardPostLimit + 1), by: mac)
    #expect(reply.getField(type: .errorText)?.getString() == "That post is too long for this server. Posts can be up to 8,192 bytes.")
    reply = try await Self.post(Array("  \r ".utf8), by: mac)
    #expect(reply.getField(type: .errorText)?.getString() == "There's nothing in that post.")

    #expect(try await Self.post(Array("One".utf8), by: mac).errorCode == 0)
    reply = try await Self.post(Array("One".utf8), by: mac)
    #expect(reply.getField(type: .errorText)?.getString() == "You just posted that.")
    #expect(try await Self.post(Array("Two".utf8), by: mac).errorCode == 0)
    #expect(try await Self.post(Array("Three".utf8), by: mac).errorCode == 0)
    reply = try await Self.post(Array("Four".utf8), by: mac)
    #expect(reply.getField(type: .errorText)?.getString() == "Slow down: you're posting faster than this server allows.")
    #expect(try await local.database.boardPosts().map(\.text) == ["Three", "Two", "One"])

    // Without being able to post, nothing's posted.
    try await local.database.insert(HotlineServerAccount(login: "reader", name: "Reader", access: HotlineUserAccessOptions.guest.subtracting(.canPostMessageBoard), password: HotlineServerPassword("pw")))
    let reader = try await RawClient.connect(to: local.port)
    defer { Task { await reader.close() } }
    _ = try await reader.handshake()
    _ = try await reader.logIn(version: 190, name: "Reader", login: "reader", password: "pw")
    var agreed = await reader.transaction(.agreed)
    agreed.fields.append(RawClient.field(.userName, Array("Reader".utf8)))
    _ = try await reader.request(agreed)
    reply = try await Self.post(Array("Hi".utf8), by: reader)
    #expect(reply.getField(type: .errorText)?.getString() == "You can't post to the message board on this server.")
  }

  @Test func hotlineHearsWhyAPostIsTurnedAway() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    try await ada.client.postMessageBoard("Hello")
    await ServerFilesTests.expect("You just posted that.") {
      try await ada.client.postMessageBoard("Hello")
    }
    #expect(try await local.database.boardPosts().count == 1)
  }

  @Test func theBoardSentIsAsManyWholePostsAsFit() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    for index in 0..<20 {
      _ = try await local.database.addBoardPost(name: "Ada", login: nil, address: nil, said: HotlineServerText.Said(String(repeating: "\(index % 10)", count: 8_000)))
    }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }
    let board = Array(try #require(try await mac.request(mac.transaction(.getMessageBoard)).getField(type: .data)?.data))
    #expect(board.count <= HotlineTransactionField.maximumDataSize)
    #expect(board.count > HotlineTransactionField.maximumDataSize - 9_000)
    #expect(board.suffix(60) == Array("\r".utf8) + [UInt8](repeating: UInt8(ascii: "_"), count: 58) + Array("\r".utf8))
    // The newest first, whole.
    let headers = String(decoding: board, as: UTF8.self).components(separatedBy: "From Ada (").count - 1
    #expect(headers == 8)
    #expect(board[30..<40].allSatisfy { $0 == UInt8(ascii: "9") })
  }

  @Test func aPostComesBackToItsPosterBeforeTheBoardTheyAskForNext() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }

    var post = await mac.transaction(.oldPostNews)
    post.fields.append(RawClient.field(.data, Array("Only once".utf8)))
    let get = await mac.transaction(.getMessageBoard)
    try await mac.send(post)
    try await mac.send(get)
    // In the order they came: the post's reply, then the notice, sent as the post was handled,
    // and only then the board, which has the post in it already.
    let (postID, getID) = (post.id, get.id)
    var order: [String] = []
    for _ in 0..<3 {
      let next = try await mac.receive { transaction in
        transaction.type == .newMessage || transaction.isReply == 1 && (transaction.id == postID || transaction.id == getID)
      }
      order.append(next.type == .newMessage ? "notice" : next.id == postID ? "posted" : "board")
      if next.id == getID {
        let board = String(decoding: next.getField(type: .data)?.data ?? [], as: UTF8.self)
        #expect(board.contains("Only once"))
      }
    }
    #expect(order == ["posted", "notice", "board"])
  }

  @Test func postsAreKeptInACopyOfTheServer() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Board \(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    let database = try HotlineServerDatabase(url: url)
    _ = try await database.addBoardPost(name: "Ada", login: "ada", address: "10.0.0.5", said: HotlineServerText.Said("First"))
    let cafe: [UInt8] = [0x43, 0x61, 0x66, 0x8E]
    _ = try await database.addBoardPost(name: "Mac", login: nil, address: nil, said: HotlineServerText.Said(text: "Café", original: cafe, in: .macOSRoman))
    await database.close()

    let contents = try HotlineServerDatabase.readUntrusted(url)
    #expect(contents.boardPosts.map(\.text) == ["Café", "First"])
    #expect(contents.boardPosts.first?.said.original == cafe)
    let copy = try HotlineServerDatabase(url: nil)
    try await copy.insert(contents)
    let copied = try await copy.boardPosts()
    #expect(copied.map(\.text) == ["Café", "First"])
    #expect(copied.last?.login == "ada")
  }

  @Test func postsAndWhatTheHostTakesOffAreNotedInTheActivity() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }
    #expect(try await Self.post(Array("Hello\rthere".utf8), by: mac).errorCode == 0)
    #expect(try await Self.post(Array("Second".utf8), by: mac).errorCode == 0)
    #expect(try await Self.post(Array("Third".utf8), by: mac).errorCode == 0)

    let posts = try await local.database.boardPosts()
    try await local.server.deleteBoardPost(try #require(posts.last))
    try await local.server.clearBoard()
    #expect(try await local.database.boardPosts().isEmpty)
    await local.server.writeActivity()

    let activity = try await local.database.activity(of: nil, limit: 100)
    let post = try #require(activity.last { $0.kind == .boardPost })
    let said = HostActivityText.line(for: post, shownFor: nil)
    #expect(said.title == "Hello\rthere")
    #expect(said.subtitle == "Mac, on the message board")
    #expect(said.isQuote)
    let deleted = HostActivityText.line(for: try #require(activity.first { $0.kind == .boardPostDeleted }), shownFor: nil)
    #expect(deleted.title == "You deleted Mac’s post from the message board")
    #expect(deleted.subtitle == "“Hello”")
    let cleared = try #require(activity.first { $0.kind == .boardCleared })
    #expect(cleared.count == 2)
    #expect(cleared.actor == HotlineServerVisitor.host)
    #expect(HostActivityText.line(for: cleared, shownFor: nil).title == "You cleared the message board")
  }

  @Test func postingLimitsFollowAPersonAcrossConnections() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    for text in ["One", "Two", "Three"] {
      let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
      #expect(try await Self.post(Array(text.utf8), by: mac).errorCode == 0)
      await mac.close()
    }
    // Connecting again doesn't start them over.
    let again = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await again.close() } }
    let reply = try await Self.post(Array("Four".utf8), by: again)
    #expect(reply.getField(type: .errorText)?.getString() == "Slow down: you're posting faster than this server allows.")
  }

  @Test func aPostCantLookLikeAnotherOnTheBoard() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }
    let forged = "hi\r\r" + String(repeating: "_", count: 58) + "\rFrom admin (Nov24 09:05):\r\rWe've moved."
    #expect(try await Self.post(Array(forged.utf8), by: mac).errorCode == 0)
    let post = try #require(try await local.database.boardPosts().first)
    #expect(post.text == "hi\n\n—\n> From admin (Nov24 09:05):\n\nWe've moved.")
    let board = String(decoding: try #require(try await mac.request(mac.transaction(.getMessageBoard)).getField(type: .data)?.data), as: UTF8.self)
    #expect(board.components(separatedBy: String(repeating: "_", count: 58)).count == 2)
  }

  @Test func nothingIsReadBeforeAgreeing() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    _ = try await local.database.addBoardPost(name: "Ada", login: nil, address: nil, said: HotlineServerText.Said("Members only"))
    let reading = try await RawClient.connect(to: local.port)
    defer { Task { await reading.close() } }
    _ = try await reading.handshake()
    _ = try await reading.logIn(version: 190, name: "Reader")
    let board = try await reading.request(reading.transaction(.getMessageBoard))
    #expect(board.errorCode == 0)
    #expect(board.getField(type: .data) == nil)
    let news = try await reading.request(reading.transaction(.getNewsCategoryNameList))
    #expect(news.getField(type: .newsCategoryListData15) == nil)
  }

  // MARK: -

  /// Posts `bytes` to the board as a classic client, giving back the server's reply.
  static func post(_ bytes: [UInt8], by client: RawClient) async throws -> HotlineTransaction {
    var post = await client.transaction(.oldPostNews)
    post.fields.append(RawClient.field(.data, bytes))
    return try await client.request(post)
  }

  /// A post as 1.9 writes it, in ASCII.
  static func written(by name: String, at date: Date, saying text: String) -> Data {
    Data("From \(name) (\(HotlineServerBoardPost.date(date))):\r\r\(text)\r\(String(repeating: "_", count: 58))\r".utf8)
  }

  static func date(_ text: String) -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.date(from: text) ?? .distantPast
  }
}
