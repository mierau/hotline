import Foundation
import NetSocket
import Testing
@testable import Hotline

/// Coming in: the handshake, logging in, the agreement, and who's let in when.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerLoginTests {
  @Test func guestsLogInAndSeeThemselvesListed() async throws {
    let local = try await LocalServer.start { $0.name = "The Rusty Modem" }
    defer { Task { await local.stop() } }

    let ada = try await local.connect(name: "Ada", icon: 414)
    defer { Task { await ada.disconnect() } }

    #expect(await ada.client.serverVersion == HotlineServer.version)
    #expect(await ada.client.server?.name == "The Rusty Modem")
    let users = try await ada.client.getUserList()
    #expect(users.map(\.name) == ["Ada"])
    #expect(users.first?.iconID == 414)
    #expect(await local.server.people().map(\.name) == ["Ada"])
  }

  @Test func theAgreementIsSentOrSaidToBeNone() async throws {
    let withAgreement = try await LocalServer.start {
      $0.agreement = "Be **kind**."
      $0.showsAgreement = true
    }
    defer { Task { await withAgreement.stop() } }
    let ada = try await withAgreement.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    #expect(await ada.events.first { if case .showAgreement(let text) = $0 { text } else { nil } } == "Be **kind**.")

    let without = try await LocalServer.start()
    defer { Task { await without.stop() } }
    let bea = try await without.connect(name: "Bea")
    defer { Task { await bea.disconnect() } }
    let said = await bea.events.first { if case .showAgreement(let text) = $0 { Optional(text) } else { nil } }
    #expect(said == .some(nil))

    // One that's written but turned off isn't shown either.
    let off = try await LocalServer.start { $0.agreement = "Be kind." }
    defer { Task { await off.stop() } }
    let cy = try await off.connect(name: "Cy")
    defer { Task { await cy.disconnect() } }
    let shown = await cy.events.first { if case .showAgreement(let text) = $0 { Optional(text) } else { nil } }
    #expect(shown == .some(nil))
  }

  @Test func accountsTakeOnlyTheirOwnPassword() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    try await local.database.insert(HotlineServerAccount(login: "bea", name: "Bea", access: .guest, password: HotlineServerPassword("hunter2")))

    let bea = try await local.connect(name: "Bea", login: "bea", password: "hunter2")
    await bea.disconnect()
    // Logins aren't told apart by case.
    let again = try await local.connect(name: "Bea", login: "BEA", password: "hunter2")
    await again.disconnect()

    await #expect {
      _ = try await local.connect(name: "Bea", login: "bea", password: "wrong")
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message == "The login or password is incorrect."
    }
  }

  @Test func guessingIsSlowedDown() async throws {
    let local = try await LocalServer.start { $0.limits.maxFailedLogins = 2 }
    defer { Task { await local.stop() } }
    try await local.database.insert(HotlineServerAccount(login: "bea", name: "Bea", access: .guest, password: HotlineServerPassword("hunter2")))

    for _ in 0..<2 {
      _ = try? await local.connect(login: "bea", password: "wrong")
    }
    // Even the right password waits now.
    await #expect {
      _ = try await local.connect(login: "bea", password: "hunter2")
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message?.hasPrefix("Too many failed logins") == true
    }
  }

  @Test func guestsCanBeKeptOut() async throws {
    let local = try await LocalServer.start { $0.allowsGuests = false }
    defer { Task { await local.stop() } }
    await #expect {
      _ = try await local.connect()
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message == "This server doesn't allow guests."
    }
  }

  @Test func othersSeeSomeoneArriveAndLeave() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    let bea = try await local.connect(name: "Bea", icon: 200)
    let arrived = try #require(await ada.events.first { if case .userChanged(let user) = $0, user.name == "Bea" { user } else { nil } })
    #expect(arrived.iconID == 200)

    await bea.disconnect()
    let left = await ada.events.first { if case .userDisconnected(let id) = $0 { id } else { nil } }
    #expect(left == arrived.id)
    #expect(await eventually { await local.server.people().map(\.name) == ["Ada"] ? true : nil } == true)
  }

  @Test func classicClientsComeInOnceTheyAgree() async throws {
    let local = try await LocalServer.start {
      $0.agreement = "Be kind."
      $0.showsAgreement = true
    }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    let classic = try await RawClient.connect(to: local.port)
    #expect(try await classic.handshake() == 0)
    let reply = try await classic.logIn(version: 190)
    #expect(reply.errorCode == 0)
    let version = try #require(reply.getField(type: .versionNumber))
    #expect(version.dataSize == 2)
    #expect(version.getUInt16() == HotlineServer.version)

    // It reads the agreement, in Mac OS Roman with carriage returns, and isn't shown until it agrees.
    let agreement = try await classic.receive { $0.type == .showAgreement }
    #expect(agreement.getField(type: .data)?.getString() == "Be kind.")
    #expect(await local.server.people().map(\.name) == ["Ada"])

    var agreed = await classic.transaction(.agreed)
    agreed.setFieldText(type: .userName, val: "Zoë", encoding: .macOSRoman)
    agreed.setFieldUInt16(type: .userIconID, val: 191)
    agreed.setFieldUInt16(type: .options, val: 0)
    #expect(try await classic.request(agreed).errorCode == 0)

    let access = try await classic.receive { $0.type == .userAccess }
    #expect(access.getField(type: .userAccess)?.dataSize == 8)
    let arrived = try #require(await ada.events.first { if case .userChanged(let user) = $0, user.iconID == 191 { user } else { nil } })
    #expect(arrived.name == "Zoë")
    await classic.close()
  }

  @Test func onlyHotlineClientsGetPastHello() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let stranger = try await RawClient.connect(to: local.port)
    try await stranger.socket.write(Data("GET / HTTP/1.1\r\n".utf8))
    #expect(await stranger.isClosed())
  }

  @Test func connectionsThatNeverLogInAreClosed() async throws {
    let local = try await LocalServer.start { $0.limits.loginTimeout = .milliseconds(300) }
    defer { Task { await local.stop() } }
    let idle = try await RawClient.connect(to: local.port)
    #expect(try await idle.handshake() == 0)
    #expect(await idle.isClosed())
  }

  @Test func oversizedOrGarbledTransactionsOnlyCloseTheirConnection() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    // A header claiming 100 MB.
    let greedy = try await RawClient.connect(to: local.port)
    _ = try await greedy.handshake()
    var header = Data([0, 0, 0, 107, 0, 0, 0, 1, 0, 0, 0, 0])
    header.append(UInt32(100_000_000), endian: .big)
    header.append(UInt32(100_000_000), endian: .big)
    try await greedy.socket.write(header)
    #expect(await greedy.isClosed())

    // Random bytes, straight after hello.
    for _ in 0..<5 {
      let noisy = try await RawClient.connect(to: local.port)
      _ = try await noisy.handshake()
      _ = try? await noisy.socket.write(Data((0..<512).map { _ in UInt8.random(in: 0...255) }))
      await noisy.close()
    }

    // Everyone else carries on.
    #expect(try await ada.client.getUserList().map(\.name) == ["Ada"])
  }

  @Test func repliesThatComeStraightBackArentLost() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    // A reply that beat the client to waiting for it used to be dropped, and the request then
    // waited 30 seconds. A server on this Mac answers that fast. Well under 30 seconds, however
    // busy the Mac is with other tests, means none was.
    let started = ContinuousClock.now
    for _ in 0..<200 {
      _ = try await ada.client.getUserList()
    }
    #expect(ContinuousClock.now - started < .seconds(25))
  }

  @Test func stoppingDisconnectsEveryoneAndFreesThePort() async throws {
    let local = try await LocalServer.start()
    let ada = try await local.connect(name: "Ada")

    await local.stop()
    let message = await ada.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } }
    #expect(message == "The server is shutting down.")
    #expect(await local.server.status.isRunning == false)

    // It starts again on the same port, and takes people again.
    try await local.server.start()
    defer { Task { await local.stop() } }
    let again = try await local.connect(name: "Ada")
    #expect(try await again.client.getUserList().map(\.name) == ["Ada"])
    await again.disconnect()
  }

  @Test func stoppingTellsEveryoneWhatItsHostSays() async throws {
    // Tidied, and cut at a whole character to the 255 bytes classic clients show, or the usual
    // words when there's nothing to say.
    let cases = [
      ("  Back in ten minutes!\n", "Back in ten minutes!"),
      (" \n ", HotlineServer.defaultStopMessage),
      (String(repeating: "é", count: 200), String(repeating: "é", count: 127)),
    ]
    for (said, shown) in cases {
      let local = try await LocalServer.start()
      let ada = try await local.connect(name: "Ada")
      await local.server.stop(message: said)
      let message = await ada.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } }
      #expect(message == shown)
    }
  }
}
