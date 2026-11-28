import Foundation
import Testing
@testable import Hotline

/// People on the server: messages, info, changes, idling, broadcasts, and being shown the door.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerUsersTests {
  @Test func privateMessagesArriveWithWhoSentThem() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    let bea = try await local.connect(name: "Bea")
    defer { Task { await ada.disconnect(); await bea.disconnect() } }
    let adaID = try await local.userID(of: "Ada")
    let beaID = try await local.userID(of: "Bea")

    try await ada.client.sendInstantMessage("lunch?", to: beaID, quoting: "earlier")
    let message = await bea.events.first { if case .privateMessage(let from, let name, let text, let quoting, let kind) = $0 { (from, name, text, quoting, kind) } else { nil } }
    #expect(message?.0 == adaID)
    #expect(message?.1 == "Ada")
    #expect(message?.2 == "lunch?")
    #expect(message?.3 == "earlier")
    #expect(message?.4 == .message)
  }

  @Test func peopleWhoAreAwayAnswerByThemselves() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    let bea = try await local.connect(name: "Bea")
    defer { Task { await ada.disconnect(); await bea.disconnect() } }
    let beaID = try await local.userID(of: "Bea")

    try await bea.client.setClientUserInfo(username: "Bea", iconID: 128, options: .automaticResponse, autoresponse: "Back soon")
    // The server takes each person's requests in turn, so once this one's answered, it has her
    // response, however busy the Mac is.
    _ = try await bea.client.getUserList()

    try await ada.client.sendInstantMessage("there?", to: beaID)
    let response = await ada.events.first { if case .privateMessage(_, _, let text, _, let kind) = $0, kind == .automaticResponse { text } else { nil } }
    #expect(response == "Back soon")
  }

  @Test func messagesToPeopleWhoRefuseThemSayWhy() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    let bea = try await local.connect(name: "Bea")
    defer { Task { await ada.disconnect(); await bea.disconnect() } }
    let beaID = try await local.userID(of: "Bea")

    try await bea.client.setClientUserInfo(username: "Bea", iconID: 128, options: .refusePrivateMessages)
    let refuses = await ada.events.first { if case .userChanged(let user) = $0, user.refusesPrivateMessages { user.id } else { nil } }
    #expect(refuses == beaID)

    await #expect {
      try await ada.client.sendInstantMessage("hi", to: beaID)
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message == "Bea isn't accepting private messages."
    }
  }

  @Test func namesAndIconsChangeForEveryone() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    let bea = try await local.connect(name: "Bea")
    defer { Task { await ada.disconnect(); await bea.disconnect() } }

    try await bea.client.setClientUserInfo(username: "Beatrice", iconID: 333)
    let changed = await ada.events.first { if case .userChanged(let user) = $0, user.name == "Beatrice" { user.iconID } else { nil } }
    #expect(changed == 333)
  }

  @Test func idlePeopleShowAsIdleUntilTheyDoSomething() async throws {
    let local = try await LocalServer.start { $0.limits.idleAfter = .zero }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    let bea = try await local.connect(name: "Bea")
    defer { Task { await ada.disconnect(); await bea.disconnect() } }

    await local.server.keepHouse()
    #expect(await ada.events.first { if case .userChanged(let user) = $0, user.name == "Bea", user.isIdle { true } else { nil } } == true)

    ada.events.removeAll()
    try await bea.client.sendChat("back")
    #expect(await ada.events.first { if case .userChanged(let user) = $0, user.name == "Bea", !user.isIdle { true } else { nil } } == true)
  }

  @Test func detailsAreForThoseWhoCanSeeThem() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    let host = try await local.connectAsAdmin()
    defer { Task { await ada.disconnect(); await host.disconnect() } }
    let adaID = try await local.userID(of: "Ada")
    let hostID = try await local.userID(of: "Host")

    // Guests can't see others', but can see their own.
    await #expect(throws: HotlineClientError.self) {
      _ = try await ada.client.getClientInfoText(for: hostID)
    }
    #expect(try await ada.client.getClientInfoText(for: adaID)?.username == "Ada")

    let details = try #require(try await host.client.getClientInfoText(for: adaID))
    #expect(details.details.contains("Address: 127.0.0.1"))
    #expect(details.details.contains("Account: guest"))
  }

  @Test func broadcastsReachEveryoneAsServerMessages() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    let host = try await local.connectAsAdmin()
    defer { Task { await ada.disconnect(); await host.disconnect() } }

    try await host.client.sendBroadcast("Server restarting soon")
    #expect(await ada.events.first { if case .serverMessage(let text) = $0 { text } else { nil } } == "Server restarting soon")

    // Guests can't.
    try await ada.client.sendBroadcast("Me too")
    #expect(await host.events.none { if case .serverMessage(let text) = $0, text == "Me too" { text } else { nil } })
  }

  @Test func bannedPeopleAreDisconnectedAndKeptOut() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    addresses.current = "203.0.113.7"
    let ada = try await local.connect(name: "Ada")
    defer { Task { await host.disconnect() } }
    let adaID = try await local.userID(of: "Ada")

    try await host.client.disconnectUser(userID: adaID, options: .permanentlyBan, name: "Ada")
    #expect(await ada.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } == "You were banned by Host.")
    #expect(try await local.database.bans().map(\.address) == ["203.0.113.7"])

    // Told why when they try again.
    await #expect {
      _ = try await local.connect(name: "Ada again")
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message == "You're banned from this server."
    }

    await local.server.liftBan(address: "203.0.113.7")
    let back = try await local.connect(name: "Ada")
    await back.disconnect()
  }

  @Test func aBanFromAnAdminSaysWhoBannedThemAndWhy() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    try await local.database.insert(HotlineServerAccount(login: "mod", name: "Mod", access: [.canDisconnectUsers], password: HotlineServerPassword("pw", iterations: 1_000)))
    addresses.current = "198.51.100.1"
    let mod = try await local.connect(name: "Mod", login: "mod", password: "pw")
    addresses.current = "198.51.100.2"
    let chief = try await ServerAccountsTests.classic(on: local, login: "chief", access: [.canDisconnectUsers])
    addresses.current = "203.0.113.7"
    let ada = try await local.connect(name: "Ada")
    addresses.current = "203.0.113.8"
    let bea = try await local.connect(name: "Bea")
    defer { Task { await mod.disconnect(); await chief.close() } }

    // As Hotline and classic clients send a ban, with who it is, which is no reason.
    try await mod.client.disconnectUser(userID: try await local.userID(of: "Ada"), options: .permanentlyBan, name: "Ada")
    #expect(await ada.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } == "You were banned by Mod.")
    // With a reason in its place, which they're told, and which is kept.
    var request = await chief.transaction(.disconnectUser)
    request.setFieldUInt16(type: .userID, val: try await local.userID(of: "Bea"))
    request.setFieldUInt16(type: .options, val: HotlineUserDisconnectOptions.temporarilyBan.rawValue)
    request.setFieldText(type: .data, val: "Spamming the board", encoding: .macOSRoman)
    #expect(try await chief.request(request).errorCode == 0)
    #expect(await bea.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } == "You were banned by Chief for 30 minutes: “Spamming the board”")

    let bans = await local.server.bans()
    #expect(bans.map(\.name) == ["Bea", "Ada"])
    #expect(bans[0].reason == "Spamming the board" && bans[0].bannedBy == "Chief" && bans[0].bannedByLogin == "chief")
    #expect(bans[1].reason == nil && bans[1].bannedBy == "Mod" && bans[1].bannedByLogin == "mod")
    // Kept with the ban that's saved.
    #expect(try await local.database.bans().first?.bannedBy == "Mod")
  }

  @Test func aTemporaryBanLastsThirtyMinutes() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }
    addresses.current = "203.0.113.7"
    let ada = try await local.connect(name: "Ada")

    // As Hotline's Ban for 30 Minutes sends it, which they're told.
    try await host.client.disconnectUser(userID: try await local.userID(of: "Ada"), options: .temporarilyBan, name: "Ada")
    #expect(await ada.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } == "You were banned by Host for 30 minutes.")
    let ban = try #require(await local.server.bans().first)
    #expect(ban.address == "203.0.113.7" && ban.isForNow && !ban.isForFlooding)
    #expect(abs((ban.expires ?? .distantPast).timeIntervalSinceNow - 1_800) < 60)

    // Told how long's left when they try again, and not that they were flooding.
    await #expect {
      _ = try await local.connect(name: "Ada again")
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message == "You're banned from this server. You can connect again in 30 minutes."
    }

    // Let back in once it's over.
    let list = await local.server.banList
    #expect(list.contains("203.0.113.7", now: .now + .seconds(29 * 60)))
    #expect(!list.contains("203.0.113.7", now: .now + .seconds(31 * 60)))
  }

  @Test func aBanCanBeForADayAndOutlastsARestart() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    try await local.database.insert(HotlineServerAccount(login: "mod", name: "Mod", access: [.canDisconnectUsers], password: HotlineServerPassword("pw", iterations: 1_000)))
    let mod = try await local.connect(name: "Mod", login: "mod", password: "pw")
    defer { Task { await mod.disconnect() } }
    addresses.current = "203.0.113.7"
    let ada = try await local.connect(name: "Ada")

    // Hotline's told it can ask for a length, which classic servers don't say.
    #expect(await mod.client.server?.features == [.banLengths])
    try await mod.client.disconnectUser(userID: try await local.userID(of: "Ada"), options: .temporarilyBan, length: .seconds(86_400), reason: "Spamming")
    #expect(await ada.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } == "You were banned by Mod for 1 day: “Spamming”")

    // Saved, as it's longer than classic servers' own, with who did it and why.
    let ban = try #require(await local.server.bans().first)
    #expect(!ban.isForNow && ban.reason == "Spamming" && ban.bannedBy == "Mod")
    #expect(abs((ban.expires ?? .distantPast).timeIntervalSinceNow - 86_400) < 60)
    #expect(try await local.database.bans().map(\.address) == ["203.0.113.7"])
    await #expect {
      _ = try await local.connect(name: "Ada again")
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message == "You're banned from this server. You can connect again in 24 hours."
    }

    // Still there once the server's started again.
    await local.server.stop()
    try await local.server.start()
    #expect(local.server.isBanned("203.0.113.7"))
  }

  @Test func banLengthsAreKeptToAMinuteUpToAYear() {
    #expect(HotlineServer.banLength(.seconds(5)) == .seconds(60))
    #expect(HotlineServer.banLength(.seconds(86_400)) == .seconds(86_400))
    #expect(HotlineServer.banLength(.seconds(10 * 365 * 86_400)) == .seconds(365 * 86_400))
    #expect(HotlineServer.banLengthText(.seconds(1_800)) == "30 minutes")
    #expect(HotlineServer.banLengthText(.seconds(86_400)) == "1 day")
    #expect(HotlineServer.banLengthText(.seconds(14 * 86_400)) == "2 weeks")
    #expect(HotlineServer.banLengthText(.seconds(5_000)) == "84 minutes")
  }

  @Test func waitsAreSaidInTheUnitsThatFitThem() {
    #expect(HotlineServer.waitText(.seconds(20)) == "20 seconds")
    #expect(HotlineServer.waitText(.seconds(30 * 60)) == "30 minutes")
    #expect(HotlineServer.waitText(.seconds(3_600)) == "60 minutes")
    #expect(HotlineServer.waitText(.seconds(86_400)) == "24 hours")
    #expect(HotlineServer.waitText(.seconds(7 * 86_400)) == "7 days")
  }

  @Test func ipv6BansAreForTheirWholeNetwork() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }
    addresses.current = "2001:db8:1:2::5"
    _ = try await local.connect(name: "Ada")

    try await host.client.disconnectUser(userID: try await local.userID(of: "Ada"), options: .temporarilyBan)
    #expect(await eventually { await local.server.people().count == 1 ? true : nil } == true)
    // Another address on that network, as the same machine can have any of them, is banned too.
    addresses.current = "2001:db8:1:2:abcd::1"
    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect(name: "Ada")
    }
    // Another network isn't.
    addresses.current = "2001:db8:1:3::5"
    await (try await local.connect(name: "Bea")).disconnect()
  }

  @Test func someoneWhoCantBeDisconnectedIsnt() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    var access = HotlineUserAccessOptions.guest
    access.insert(.cantBeDisconnected)
    try await local.database.insert(HotlineServerAccount(login: "sturdy", name: "Sturdy", access: access))
    let sturdy = try await local.connect(name: "Sturdy", login: "sturdy")
    let host = try await local.connectAsAdmin()
    defer { Task { await sturdy.disconnect(); await host.disconnect() } }

    await #expect {
      try await host.client.disconnectUser(userID: try await local.userID(of: "Sturdy"))
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message == "Sturdy can't be disconnected."
    }
  }
}
