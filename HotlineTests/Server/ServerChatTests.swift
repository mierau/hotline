import Foundation
import Testing
@testable import Hotline

/// Chat, public and private, as everyone in it sees it.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerChatTests {
  @Test func chatReachesEveryoneAndReadsAsFromWhoSaidIt() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    let longName = "Bartholomew the Third"
    let bart = try await local.connect(name: longName)
    defer { Task { await ada.disconnect(); await bart.disconnect() } }

    try await bart.client.sendChat("hello: there")
    for client in [ada, bart] {
      // Including the one who said it, whose client only shows its own lines when they come back.
      let line = try #require(await client.events.first { if case .chatMessage(let text) = $0 { text } else { nil } })
      let message = ChatMessage(text: line, type: .message, date: .now, names: ["Ada", longName])
      #expect(message.username == longName)
      #expect(message.text == "hello: there")
    }

    try await ada.client.sendChat("waves", announce: true)
    let emote = await bart.events.first { if case .chatMessage(let text) = $0, text.contains("***") { text } else { nil } }
    #expect(emote == "\r *** Ada waves")
  }

  @Test func shortNamesLineUpAsClassicClientsShowThem() {
    #expect(HotlineServerText.chatLine(from: "Ada", saying: "hi", emote: false) == "\r          Ada:  hi")
    #expect(HotlineServerText.chatLine(from: "Bartholomew the Third", saying: "hi", emote: false) == "\rBartholomew the Third:  hi")
  }

  @Test func classicClientsGetMacRomanAndCarriageReturns() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let classic = try await RawClient.connect(to: local.port)
    _ = try await classic.handshake()
    _ = try await classic.logIn(version: 190, name: "Old Mac")
    var agreed = await classic.transaction(.agreed)
    agreed.setFieldText(type: .userName, val: "Old Mac", encoding: .macOSRoman)
    _ = try await classic.request(agreed)

    let ada = try await local.connect(name: "Zoë")
    defer { Task { await ada.disconnect() } }
    try await ada.client.sendChat("café\nau lait")

    let line = try await classic.receive { $0.type == .chatMessage }
    let bytes = try #require(line.getField(type: .data)?.data)
    #expect(bytes == HotlineTextEncoding.macOSRoman.bytes("\r          Zoë:  café\r          Zoë:  au lait"))
    await classic.close()
  }

  @Test func classicClientsGetWhatOthersWroteAsTheyWroteIt() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    // Japanese, French and Russian Macs, which the server can't all read, or tell apart.
    let speakers = [
      (name: written("はなこ", .shiftJIS), saying: written("こんにちは、元気？", .shiftJIS)),
      // Short enough to make Shift-JIS too, "très" can't show the server what he writes.
      (name: written("Éméric", .macOSRoman), saying: written("très", .macOSRoman)),
      (name: written("Иван", macCyrillic), saying: written("Привет, как дела?", macCyrillic)),
    ]
    var clients: [RawClient] = []
    for speaker in speakers {
      clients.append(try await RawClient.classic(to: local.port, named: speaker.name))
    }
    defer { Task { for client in clients { await client.close() } } }

    // Each gets every line as the very bytes it was written in, with its name in front, as
    // classic servers pass it on, right-aligned in 13 bytes.
    for (speaker, client) in zip(speakers, clients) {
      try await client.chat(speaker.saying)
      let padding = [UInt8](repeating: 0x20, count: 13 - speaker.name.count)
      let line: [UInt8] = [0x0D] + padding + speaker.name + Array(":  ".utf8) + speaker.saying
      for listener in clients {
        #expect(try await listener.nextChatLine() == line)
      }
    }
  }

  @Test func japaneseMacsAndModernClientsReadEachOther() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    // Hiragana all through her name says she writes Japanese.
    let hanako = try await RawClient.classic(to: local.port, named: written("はなこ", .shiftJIS))
    let zoe = try await RawClient.connect(to: local.port)
    _ = try await zoe.handshake()
    _ = try await zoe.logIn(version: 123, nameBytes: Array("Zoë".utf8))
    defer { Task { await hanako.close(); await zoe.close() } }

    // A modern client's Japanese reaches her in Shift-JIS, which has no "ë".
    try await zoe.chat(Array("こんにちは".utf8))
    #expect(try await hanako.nextChatLine() == Array("\r          Zo?:  ".utf8) + written("こんにちは", .shiftJIS))
    #expect(try await zoe.nextChatLine() == Array("\r          Zoë:  こんにちは".utf8))

    // And hers reaches modern clients in UTF-8, as does her name, however short what she says.
    try await hanako.chat(written("了解", .shiftJIS))
    #expect(try await zoe.nextChatLine() == Array("\r\(String(repeating: " ", count: 10))はなこ:  了解".utf8))
    let own: [UInt8] = [0x0D] + [UInt8](repeating: 0x20, count: 7) + written("はなこ:  了解", .shiftJIS)
    #expect(try await hanako.nextChatLine() == own)
    let list = try await zoe.request(await zoe.transaction(.getUserNameList))
    let names = list.fields.filter { $0.type == .userNameWithInfo }.compactMap { HotlineUser(from: $0.data)?.name }
    #expect(names.contains("はなこ"))
  }

  @Test func classicClientsAreListedAndMessagedAsTheyWrote() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    // No hiragana in his name, so it's not sure that he writes Japanese, which doesn't matter.
    let taroName = written("山田", .shiftJIS)
    let hanako = try await RawClient.classic(to: local.port, named: written("はなこ", .shiftJIS))
    let taro = try await RawClient.classic(to: local.port, named: taroName)
    defer { Task { await hanako.close(); await taro.close() } }

    // Listed as they wrote their names: an ID, an icon, flags, and the name's length, then it.
    let list = try await taro.request(await taro.transaction(.getUserNameList))
    let records = list.fields.filter { $0.type == .userNameWithInfo }.map(\.data)
    #expect(records.contains { Array($0.dropFirst(8)) == taroName })
    let hanakoRecord = try #require(records.first { Array($0.dropFirst(8)) == written("はなこ", .shiftJIS) })
    let hanakoID = UInt16(hanakoRecord[0]) << 8 | UInt16(hanakoRecord[1])

    // Messaged as written, from who wrote it.
    var message = await taro.transaction(.sendInstantMessage)
    message.setFieldUInt16(type: .userID, val: hanakoID)
    message.fields.append(RawClient.field(.data, written("元気？", .shiftJIS)))
    _ = try await taro.request(message)
    let received = try await hanako.receive { $0.type == .serverMessage }
    #expect(received.getField(type: .data)?.data == written("元気？", .shiftJIS))
    #expect(received.getField(type: .userName)?.data == taroName)
  }

  @Test func namesAreReadAgainOnceItsClearHowSomeoneWrites() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    // A French name reads as French from the start.
    let emeric = try await RawClient.classic(to: local.port, named: written("Éméric", .macOSRoman))
    // A kanji on its own, though, reads as well as Mac OS Roman, "èt", as Japanese, "春".
    let haru = try await RawClient.classic(to: local.port, named: written("春", .shiftJIS))
    defer { Task { await emeric.close(); await haru.close() } }
    #expect(await local.server.people().contains { $0.name == "Éméric" })
    #expect(await local.server.people().contains { $0.name == "èt" })

    // Hiragana all through what she says shows she writes Japanese, so from then on it's all read
    // as Japanese, and everyone's shown the name she gave.
    try await haru.chat(written("こんにちは、元気？", .shiftJIS))
    let renamed = await ada.events.first { if case .userChanged(let user) = $0, user.name == "春" { user } else { nil } }
    #expect(renamed != nil)
    let heard = await ada.events.first { if case .chatMessage(let text) = $0, text.hasSuffix("元気？") { text } else { nil } }
    #expect(heard == "\r\(String(repeating: " ", count: 12))春:  こんにちは、元気？")
    #expect(await local.server.people().contains { $0.name == "春" })
  }

  @Test func classicBytesThatMakeUTF8AreTidiedAsUTF8Is() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let one = try await RawClient.classic(to: local.port, named: Array("One".utf8))
    let two = try await RawClient.classic(to: local.port, named: Array("Two".utf8))
    defer { Task { await one.close(); await two.close() } }
    try await one.chat(written("Un café, merci", .macOSRoman))
    _ = try await two.nextChatLine()

    // A modern client taken for a classic one would read these as UTF-8, and the override would
    // turn the rest of the line around, so it's left out, as it is from UTF-8 text.
    try await one.chat(Array("abc\u{202E}def".utf8))
    #expect(try await two.nextChatLine() == Array("\r          One:  abcdef".utf8))
  }

  @Test func chatKeepsToAPace() async throws {
    let local = try await LocalServer.start {
      // Two short lines' worth, and no more.
      $0.limits.textBurst = 256
      $0.limits.textPerSecond = 0
    }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    for line in ["one", "two", "three"] {
      try await ada.client.sendChat(line)
    }
    let told = await ada.events.first { if case .serverMessage(let text) = $0 { text } else { nil } }
    #expect(told == "Your message wasn't sent, because you've sent as much as this server allows.")
    #expect(await ada.events.none { if case .chatMessage(let text) = $0, text.hasSuffix("three") { text } else { nil } })
  }

  @Test func chatIsPaidForAsItReachesPeopleNamesAndAll() async throws {
    let local = try await LocalServer.start {
      // A burst, and nothing more, so what reaches people is what the burst allows.
      $0.limits.textBurst = 8_192
      $0.limits.textPerSecond = 0
    }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    // As long a name as there can be, which goes at the start of every line.
    let flooder = try await local.connect(name: String(repeating: "N", count: 64))
    defer { Task { await ada.disconnect(); await flooder.disconnect() } }

    // As many one-letter lines as a message can have, which cost little to send and a lot to read.
    let lines = String(repeating: "a\r", count: HotlineServerText.chatLines)
    for _ in 0..<20 {
      try await flooder.client.sendChat(lines)
    }
    let told = await flooder.events.first { if case .serverMessage(let text) = $0 { text } else { nil } }
    #expect(told == "Your message wasn't sent, because you've sent as much as this server allows.")
    // What was said before Ada's own line reaches her before it does.
    try await ada.client.sendChat("done")
    #expect(await ada.events.first { if case .chatMessage(let text) = $0, text.hasSuffix("Ada:  done") { text } else { nil } } != nil)
    let reached = ada.events.all { if case .chatMessage(let text) = $0, text.contains("N:  a") { text.utf8.count } else { nil } }
    #expect(!reached.isEmpty)
    #expect(reached.reduce(0, +) <= 8_192)
  }

  @Test func refusalsSayWhatDidntHappenAndWhenToTryAgain() {
    #expect(HotlineServer.refusal("Your message wasn't sent", wait: .seconds(19.2)) == "Your message wasn't sent, because you've sent a lot in a short time. Try again in 20 seconds.")
    #expect(HotlineServer.refusal(wait: .milliseconds(300)) == "You've sent a lot in a short time. Try again in 1 second.")
    #expect(HotlineServer.refusal(done: "posted", within: "in the last hour", wait: .seconds(700)) == "You've posted a lot in the last hour. Try again in 12 minutes.")
    #expect(HotlineServer.refusal("The subject wasn't changed", wait: nil) == "The subject wasn't changed, because you've sent as much as this server allows.")
    #expect(HotlineServer.waitText(.seconds(59.5)) == "1 minute")
    #expect(HotlineServer.waitText(.seconds(1_800)) == "30 minutes")
  }

  @Test func classicClientsShowTheServersOwnNoticesAsServerMessages() async throws {
    let local = try await LocalServer.start {
      // Two short lines' worth, then one more each second.
      $0.limits.textBurst = 256
      $0.limits.textPerSecond = 128
    }
    defer { Task { await local.stop() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }

    for line in ["one", "two", "three"] {
      try await mac.chat(Array(line.utf8))
    }
    let notice = try await mac.receive { $0.type == .serverMessage }
    #expect(notice.getField(type: .data)?.getString() == "Your message wasn't sent, because you've sent a lot in a short time. Try again in 1 second.")
    #expect(notice.getField(type: .chatOptions)?.getInteger() == 1)
    // The host's own are theirs, as Administrator Messages.
    let macID = try await local.userID(of: "Mac")
    await local.server.message(personID: macID, "Hello from the host")
    let hosts = try await mac.receive { $0.type == .serverMessage }
    #expect(hosts.getField(type: .chatOptions) == nil)
  }

  @Test func turnedAwayChatIsAnsweredWithWhyAndHotlineKnowsWhichItWas() async throws {
    let local = try await LocalServer.start {
      // Two short lines' worth, and no more.
      $0.limits.textBurst = 256
      $0.limits.textPerSecond = 0
    }
    defer { Task { await local.stop() } }
    let why = "Your message wasn't sent, because you've sent as much as this server allows."
    // Classic clients are answered too, and drop it, as they never wait for chat to be answered.
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }
    var sent: [HotlineTransaction] = []
    for line in ["one", "two", "three"] {
      var chat = await mac.transaction(.sendChat)
      chat.fields.append(RawClient.field(.data, Array(line.utf8)))
      try await mac.send(chat)
      sent.append(chat)
    }
    let last = sent[2].id
    let answer = try await mac.receive { $0.isReply == 1 && $0.id == last }
    #expect(answer.errorCode != 0)
    #expect(answer.getField(type: .errorText)?.getString() == why)

    // Hotline's own client says which line it was, to put it back.
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    for line in ["one", "two", "three"] {
      try await ada.client.sendChat(line)
    }
    let notSent = await ada.events.first { if case .chatNotSent(let text, let chatID, let reason) = $0 { (text, chatID, reason) } else { nil } }
    #expect(notSent?.0 == "three")
    #expect(notSent?.1 == nil)
    #expect(notSent?.2 == why)
  }

  @Test @MainActor func wordsTurnedAwayGoBackWhereYouTypeAheadOfWhatsTypedSince() {
    let reason = "Your message wasn't sent, because you've sent a lot in a short time. Try again in 5 seconds."
    let hotline = HotlineState()
    hotline.handleChatNotSent("hello", chatID: nil, reason: reason)
    #expect(hotline.chatInput == "hello")

    // Ahead of what's being typed, in the order they were sent.
    let typing = HotlineState()
    typing.chatInput = "now typ"
    typing.handleChatNotSent("first", chatID: nil, reason: reason)
    #expect(typing.chatInput == "first\nnow typ")
    typing.chatInput = "first\nnow typing"
    typing.handleChatNotSent("second", chatID: nil, reason: reason)
    #expect(typing.chatInput == "first\nsecond\nnow typing")
    // Why, once, however often the same comes back.
    #expect(typing.chat.filter { $0.type == .server && $0.text == reason }.count == 1)

    // In a private chat, where it was said.
    typing.handleChatNotSent("psst", chatID: 7, reason: reason)
    #expect(typing.privateChatDrafts[7] == "psst")
  }

  @Test func peopleWhoCantChatAreToldAndUnheard() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    var access = HotlineUserAccessOptions.guest
    access.remove(.canSendChat)
    try await local.database.insert(HotlineServerAccount(login: "quiet", name: "Quiet", access: access))

    let quiet = try await local.connect(name: "Quiet", login: "quiet")
    let ada = try await local.connect(name: "Ada")
    defer { Task { await quiet.disconnect(); await ada.disconnect() } }

    try await quiet.client.sendChat("hello?")
    #expect(await quiet.events.first { if case .serverMessage(let text) = $0 { text } else { nil } } == "Your message wasn't sent, because you can't chat on this server.")
    #expect(await ada.events.none { if case .chatMessage(let text) = $0 { text } else { nil } })
  }

  // MARK: - Private Chat

  @Test func privateChatsInviteJoinTalkAndLeave() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    let bea = try await local.connect(name: "Bea")
    let cal = try await local.connect(name: "Cal")
    defer { Task { await ada.disconnect(); await bea.disconnect(); await cal.disconnect() } }
    let beaID = try await local.userID(of: "Bea")
    let adaID = try await local.userID(of: "Ada")

    let chatID = try await ada.client.inviteToNewChat(userIDs: [beaID])
    let invitation = await bea.events.first { if case .chatInvitation(let id, let from, let name, _) = $0 { (id, from, name) } else { nil } }
    #expect(invitation?.0 == chatID)
    #expect(invitation?.1 == adaID)
    #expect(invitation?.2 == "Ada")

    // Cal wasn't asked.
    await #expect(throws: HotlineClientError.self) {
      _ = try await cal.client.joinChat(chatID)
    }

    let joined = try await bea.client.joinChat(chatID)
    #expect(Set(joined.users.map(\.name)) == ["Ada", "Bea"])
    #expect(await ada.events.first { if case .privateChatUserChanged(chatID, let user) = $0 { user.name } else { nil } } == "Bea")

    try await ada.client.sendChat("just us", chatID: chatID)
    #expect(await bea.events.first { if case .privateChatMessage(chatID, let text) = $0 { text } else { nil } }?.hasSuffix("just us") == true)
    #expect(await cal.events.none { if case .chatMessage(let text) = $0, text.hasSuffix("just us") { text } else { nil } })

    try await bea.client.setChatSubject("Plans", chatID: chatID)
    for client in [ada, bea] {
      #expect(await client.events.first { if case .privateChatSubject(chatID, let subject) = $0 { subject } else { nil } } == "Plans")
    }

    try await bea.client.leaveChat(chatID)
    #expect(await ada.events.first { if case .privateChatUserLeft(chatID, let id) = $0 { id } else { nil } } == beaID)
  }
}

/// Text as a client that writes `encoding` sends it.
private func written(_ text: String, _ encoding: String.Encoding) -> [UInt8] {
  Array(text.data(using: encoding)!)
}

/// Russian, as classic Macs wrote it.
private let macCyrillic = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.macCyrillic.rawValue)))
