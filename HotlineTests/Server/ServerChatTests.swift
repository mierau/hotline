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
    #expect(told?.hasPrefix("Slow down") == true)
    #expect(await ada.events.none { if case .chatMessage(let text) = $0, text.hasSuffix("three") { text } else { nil } })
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
    #expect(await quiet.events.first { if case .serverMessage(let text) = $0 { text } else { nil } } == "You can't chat on this server.")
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
