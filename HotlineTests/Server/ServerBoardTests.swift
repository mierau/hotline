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
    #expect(reply.getField(type: .errorText)?.getString()?.hasPrefix("You've posted a lot in a short time. Try again in ") == true)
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
    let first = try await database.addBoardPost(name: "Ada", login: "ada", address: "10.0.0.5", said: HotlineServerText.Said("First"))
    let cafe: [UInt8] = [0x43, 0x61, 0x66, 0x8E]
    _ = try await database.addBoardPost(name: "Mac", login: nil, address: nil, said: HotlineServerText.Said(text: "Café", original: cafe, in: .macOSRoman))
    _ = try await database.setBoardPostHidden(id: first.id, true)
    await database.close()

    let contents = try HotlineServerDatabase.readUntrusted(url)
    #expect(contents.boardPosts.map(\.text) == ["Café", "First"])
    #expect(contents.boardPosts.first?.said.original == cafe)
    let copy = try HotlineServerDatabase(url: nil)
    try await copy.insert(contents)
    let copied = try await copy.boardPosts()
    #expect(copied.map(\.text) == ["Café", "First"])
    #expect(copied.last?.login == "ada")
    // Hidden, it stays hidden, rather than coming back on the board.
    #expect(copied.map(\.isHidden) == [false, true])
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

  @Test func theHostCanChangeWhatAPostSaysButNotWhoPostedItOrWhen() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }
    // "Café", in Mac OS Roman.
    let cafe: [UInt8] = [0x43, 0x61, 0x66, 0x8E]
    #expect(try await Self.post(cafe, by: mac).errorCode == 0)
    let post = try #require(try await local.database.boardPosts().first)

    // Unchanged, it stays as it was written, and nothing's noted.
    #expect(try await local.server.editBoardPost(post, text: "Café") == post)

    let edited = try #require(try await local.server.editBoardPost(post, text: "Café is open\r\nuntil 9"))
    #expect(edited.id == post.id)
    #expect(edited.name == "Mac")
    #expect(edited.posted == post.posted)
    #expect(edited.text == "Café is open\nuntil 9")
    #expect(try await local.database.boardPosts() == [edited])
    // Classic clients get it as it says now, in their encoding, with carriage returns.
    let board = try #require(try await mac.request(mac.transaction(.getMessageBoard)).getField(type: .data)?.data)
    #expect(Array(board).firstRange(of: cafe + Array(" is open\runtil 9".utf8)) != nil)

    // It can't be made to look like another post, or left with nothing in it, or be longer than a
    // post can be.
    let forged = try #require(try await local.server.editBoardPost(edited, text: "hi\n" + String(repeating: "_", count: 58) + "\nFrom admin (Nov24 09:05):"))
    #expect(forged.text == "hi\n—\n> From admin (Nov24 09:05):")
    await #expect(throws: HotlineServer.BoardEditFailure.empty) {
      _ = try await local.server.editBoardPost(forged, text: " \n ")
    }
    await #expect(throws: HotlineServer.BoardEditFailure.tooLong) {
      _ = try await local.server.editBoardPost(forged, text: String(repeating: "a", count: HotlineServer.boardPostLimit + 1))
    }
    // One that's gone has nothing to change.
    try await local.server.deleteBoardPost(forged)
    #expect(try await local.server.editBoardPost(forged, text: "Back again") == nil)
    #expect(try await local.database.boardPosts().isEmpty)

    // One entry for the post, edited twice, saying what it said last.
    await local.server.writeActivity()
    let edits = try await local.database.activity(of: nil, limit: 100).filter { $0.kind == .boardPostEdited }
    #expect(edits.count == 1)
    #expect(edits.first?.count == 2)
    #expect(edits.first?.actor == HotlineServerVisitor.host)
    let line = HostActivityText.line(for: try #require(edits.first), shownFor: nil)
    #expect(line.title == "You edited Mac’s post on the message board")
    #expect(line.subtitle == "“hi”")
  }

  @Test func aBoardThatsOffIsntReadOrPostedToAndKeepsItsPosts() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    _ = try await local.database.addBoardPost(name: "Ada", login: nil, address: nil, said: HotlineServerText.Said("Kept"))
    var off = local.configuration
    off.hasMessageBoard = false
    try await local.server.update(off)
    let bea = try await local.connect(name: "Bea")
    defer { Task { await bea.disconnect() } }

    await ServerFilesTests.expect("This server's message board is off.") { _ = try await bea.client.getMessageBoard() }
    await ServerFilesTests.expect("This server's message board is off.") { try await bea.client.postMessageBoard("Anyone here?") }
    #expect(try await local.database.boardPosts().map(\.text) == ["Kept"])

    // On again, it's as it was.
    try await local.server.update(local.configuration)
    #expect(try await bea.client.getMessageBoard().posts.count == 1)
  }

  @Test func whatsSentIsMadeOnceAndAgainHoweverTheBoardOrNewsChanges() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    try await ada.client.postMessageBoard("First")
    let board = try await ada.client.getMessageBoard().posts
    #expect(board.count == 1)
    #expect(try await ada.client.getMessageBoard().posts == board)
    // Changed in the database itself, as the app can, it's made again.
    try await local.database.clearBoard()
    #expect(try await ada.client.getMessageBoard().posts.isEmpty)

    let general = try #require(try await local.database.newsItems(in: 0).first)
    try await ada.client.postNewsArticle(title: "One", text: "Hello", path: [general.name])
    #expect(try await ada.client.getNewsArticles(path: [general.name]).map(\.title) == ["One"])
    #expect(try await ada.client.getNewsArticles(path: [general.name]).map(\.title) == ["One"])
    _ = try await local.database.deleteNewsArticle(in: general.id, number: 1, withReplies: true)
    #expect(try await ada.client.getNewsArticles(path: [general.name]).isEmpty)
  }

  @Test func aHiddenPostIsKeptButSentToNoOne() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    try await ada.client.postMessageBoard("Spam, spam, spam")
    try await ada.client.postMessageBoard("Hello")
    let spam = try #require(try await local.database.boardPosts().last)

    let hidden = try #require(try await local.server.hideBoardPost(spam, true))
    #expect(hidden.isHidden)
    #expect(try await ada.client.getMessageBoard().posts.count == 1)
    // Kept, for the host.
    #expect(try await local.database.boardPosts().count == 2)
    #expect(try await local.database.boardPosts().last?.isHidden == true)

    _ = try await local.server.hideBoardPost(hidden, false)
    #expect(try await ada.client.getMessageBoard().posts.count == 2)

    await local.server.writeActivity()
    let activity = try await local.database.activity(of: nil, limit: 50)
    let hid = try #require(activity.first { $0.kind == .boardPostHidden })
    #expect(hid.parts == ["Ada", "Spam, spam, spam"])
    #expect(HostActivityText.line(for: hid, shownFor: nil).title == "You hid Ada’s post on the message board")
    #expect(activity.contains { $0.kind == .boardPostShown })
  }

  @Test func banningWhoeverPostedTakesEverythingTheyPostedOff() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "203.0.113.7"
    let spammer = try await local.connect(name: "Spammer")
    defer { Task { await spammer.disconnect() } }
    addresses.current = "10.0.0.5"
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    try await spammer.client.postMessageBoard("Buy now")
    try await spammer.client.postMessageBoard("Buy again")
    try await ada.client.postMessageBoard("Hi all")

    let spam = try #require(try await local.database.boardPosts().first { $0.name == "Spammer" })
    let visitor = try #require(spam.visitor)
    #expect(visitor == HotlineServerVisitor.address("203.0.113.7"))
    #expect(spam.canBeBanned)
    await local.server.ban(visitor: visitor, address: try #require(spam.address), name: spam.name, for: .seconds(30 * 60))
    #expect(try await local.server.deleteBoardPosts(by: visitor) == 2)
    #expect(try await local.database.boardPosts().map(\.name) == ["Ada"])
    #expect(local.server.isBanned("203.0.113.7"))
  }

  @Test func theHostPostsAsTheServerToEveryoneWhoCanRead() async throws {
    let local = try await LocalServer.start { $0.name = "Rusty Modem" }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    let post = try await local.server.postToBoard("Welcome to **Rusty Modem**!", as: "Rusty Modem")
    #expect(post.name == "Rusty Modem")
    #expect(post.visitor == nil)
    #expect(!post.canBeBanned)
    let notice = try #require(await ada.events.first { if case .newsPost(let text) = $0 { text } else { nil } })
    #expect(notice.hasPrefix("From Rusty Modem ("))
    #expect(notice.contains("Welcome to **Rusty Modem**!"))
    // Held to no pace, but to what a post can be.
    for number in 1...5 {
      try await local.server.postToBoard("Notice \(number)", as: "Rusty Modem")
    }
    await #expect(throws: HotlineServer.BoardEditFailure.tooLong) {
      try await local.server.postToBoard(String(repeating: "a", count: HotlineServer.boardPostLimit + 1), as: "Rusty Modem")
    }
    #expect(try await local.database.boardPosts().count == 6)
    let notices: @Sendable (HotlineEvent) -> Bool = { if case .newsPost = $0 { true } else { false } }
    #expect(await eventually { ada.events.count(notices) == 6 ? true : nil } == true)

    await local.server.writeActivity()
    let posted = try #require(try await local.database.activity(of: nil, limit: 50).last { $0.kind == .boardPost })
    #expect(posted.visitor == HotlineServerVisitor.host)
    #expect(posted.detail == "Welcome to **Rusty Modem**!")
    #expect(HostActivityText.line(for: posted, shownFor: nil).subtitle == "You, on the message board")

    // With the board off, it's kept for when it's on, and sent to no one.
    var off = local.configuration
    off.hasMessageBoard = false
    try await local.server.update(off)
    try await local.server.postToBoard("For later", as: "Rusty Modem")
    #expect(await ada.events.none { if case .newsPost(let text) = $0, text.contains("For later") { true } else { nil } })
    #expect(ada.events.count(notices) == 6)
    #expect(try await local.database.boardPosts().first?.text == "For later")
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
    #expect(reply.getField(type: .errorText)?.getString()?.hasPrefix("You've posted a lot in a short time. Try again in ") == true)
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
