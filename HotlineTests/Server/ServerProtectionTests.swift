import Dispatch
import Foundation
import Network
import NetSocket
import SQLite3
import Testing
import UniformTypeIdentifiers
@testable import Hotline

/// What keeps a server standing when it's flooded or attacked, and what keeps anyone from doing
/// more on it than they're allowed.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerProtectionTests {
  // MARK: - New Connections

  @Test func oneAddressCanOnlyConnectSoOften() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 3, newPerSecond: 100, openPerAddress: 100, openInAll: 100))
    let start = ContinuousClock.now
    #expect((0..<3).allSatisfy { _ in gate.admits("192.168.1.20", now: start) })
    #expect(!gate.admits("192.168.1.20", now: start))
    // Someone else still can, and they can again a minute later.
    #expect(gate.admits("192.168.1.21", now: start))
    #expect(gate.admits("192.168.1.20", now: start + .seconds(61)))
  }

  @Test func onlySoManyComeInASecondFromEveryoneTogether() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 100, newPerSecond: 2, openPerAddress: 100, openInAll: 100))
    let start = ContinuousClock.now
    #expect(gate.admits("10.0.0.1", now: start))
    #expect(gate.admits("10.0.0.2", now: start))
    #expect(!gate.admits("10.0.0.3", now: start))
    #expect(gate.admits("10.0.0.3", now: start + .seconds(1)))
  }

  @Test func oneAddressCanOnlyHaveSoManyOpen() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 100, newPerSecond: 100, openPerAddress: 1, openInAll: 100))
    #expect(gate.admits("10.0.0.1"))
    gate.opened("10.0.0.1")
    #expect(!gate.admits("10.0.0.1"))
    gate.closed("10.0.0.1")
    #expect(gate.admits("10.0.0.1"))
  }

  @Test func ipv6AddressesCountByTheirNetwork() {
    #expect(HotlineServerGate.group(of: "2001:db8:1:2::1") == "2001:db8:1:2::/64")
    #expect(HotlineServerGate.group(of: "2001:db8:1:2:ffff:ffff:ffff:9") == "2001:db8:1:2::/64")
    #expect(HotlineServerGate.group(of: "2001:db8:1:3::1") == "2001:db8:1:3::/64")
    #expect(HotlineServerGate.group(of: "192.168.1.20") == "192.168.1.20")

    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 100, newPerSecond: 100, openPerAddress: 1, openInAll: 100))
    gate.opened("2001:db8:1:2::1")
    #expect(!gate.admits("2001:db8:1:2::abcd"))
    #expect(gate.admits("2001:db8:1:3::1"))
  }

  @Test func thisMacHasRoomKeptForIt() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 100, newPerSecond: 100, openPerAddress: 100, openInAll: 1))
    gate.opened("10.0.0.1")
    #expect(!gate.admits("10.0.0.2"))
    #expect(gate.admits("127.0.0.1"))
  }

  @Test func anIPv6NetworkGetsOnlySoManyTimesOneAddressesShare() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 100, newPerSecond: 100, openPerAddress: 1, openInAll: 100))
    #expect(HotlineServerGate.network(of: "2001:db8:1:2::1") == "2001:db8:1::/48")
    for network in 0..<HotlineServerGate.networkShare {
      let address = "2001:db8:1:\(network)::1"
      #expect(gate.admits(address))
      gate.opened(address)
    }
    #expect(!gate.admits("2001:db8:1:ff::1"))
    #expect(gate.admits("2001:db8:2::1"))
  }

  @Test func thisMacOnlyCountsTowardEveryoneTogether() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 1, newPerSecond: 3, openPerAddress: 1, openInAll: 100))
    let start = ContinuousClock.now
    // What comes through something on this Mac that passes connections along can be anyone's,
    // so it isn't held to one address's limits, but it's still held to everyone's, with a little
    // room kept, so the host gets in when everyone else is being turned away.
    #expect((1...3).allSatisfy { gate.admits("10.0.0.\($0)", now: start) })
    #expect(!gate.admits("10.0.0.201", now: start))
    let room = HotlineServerGate.headroomForThisMac
    #expect((0..<room).allSatisfy { _ in gate.admits("127.0.0.1", now: start) })
    #expect(!gate.admits("127.0.0.1", now: start))
  }

  // MARK: - Allowances

  @Test func allowancesHoldABurstAndFillAgain() {
    let start = ContinuousClock.now
    var allowance = HotlineServerAllowance(burst: 2, now: start)
    // Swift Testing can't watch a mutating call, so each is taken first.
    func take(at time: ContinuousClock.Instant) -> Bool {
      allowance.take(burst: 2, perSecond: 1, now: time)
    }
    let burst = [take(at: start), take(at: start), take(at: start)]
    #expect(burst == [true, true, false])
    #expect(allowance.wait(for: 1, perSecond: 1, now: start) == .seconds(1))
    let refilled = take(at: start + .seconds(1))
    #expect(refilled)
    // It never holds more than a burst, however long it's left.
    let later = start + .seconds(100)
    let afterAWhile = [take(at: later), take(at: later), take(at: later)]
    #expect(afterAWhile == [true, true, false])
    // One that doesn't fill never will.
    #expect(allowance.wait(for: 1, perSecond: 0, now: later) == nil)
  }

  @Test func reservingPastTheBurstSaysHowLongToWait() {
    let start = ContinuousClock.now
    var allowance = HotlineServerAllowance(burst: 1, now: start)
    let waits = [
      allowance.reserve(burst: 1, perSecond: 10, now: start),
      allowance.reserve(burst: 1, perSecond: 10, now: start),
      allowance.reserve(burst: 1, perSecond: 0, now: start),
    ]
    #expect(waits == [.zero, .milliseconds(100), nil])
  }

  @Test func requestFloodsAreSlowedNotDropped() async throws {
    let local = try await LocalServer.start {
      $0.limits.requestBurst = 5
      $0.limits.requestsPerSecond = 50
    }
    defer { Task { await local.stop() } }
    let flood = try await RawClient.connect(to: local.port)
    _ = try await flood.handshake()
    // In at once, as Hotline's own client is.
    _ = try await flood.logIn(version: 123, name: "Flood")
    // The login took one.
    try await Task.sleep(for: .milliseconds(100))

    let started = ContinuousClock.now
    var requests: [HotlineTransaction] = []
    for _ in 0..<30 {
      let request = await flood.transaction(.getUserNameList)
      try await flood.send(request)
      requests.append(request)
    }
    for request in requests {
      // Each is answered, if only after the ones before.
      _ = try await flood.receive { $0.isReply == 1 && $0.id == request.id }
    }
    // 25 past the burst, at 50 a second.
    #expect(ContinuousClock.now - started >= .milliseconds(400))
    #expect(!(await flood.isClosed(within: .milliseconds(100))))
    await flood.close()
  }

  @Test func anythingButALoginFirstEndsTheConnection() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let stranger = try await RawClient.connect(to: local.port)
    _ = try await stranger.handshake()
    _ = try await stranger.request(await stranger.transaction(.getUserNameList))
    #expect(await stranger.isClosed())
  }

  @Test func whatsSentBeforeLoggingInIsSmall() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let stranger = try await RawClient.connect(to: local.port)
    _ = try await stranger.handshake()
    var login = await stranger.transaction(.login)
    login.setFieldData(type: .data, val: Data(count: 20_000))
    try await stranger.send(login)
    #expect(await stranger.isClosed())
  }

  // MARK: - Reading What's Sent

  @Test func fieldsAreReadInOnePassHoweverManyTheySay() {
    // As many fields as the count can say, each of a type there isn't, with nothing in it.
    var body: [UInt8] = [0xFF, 0xFF]
    for _ in 0..<0xFFFF {
      body += [0xFF, 0xFF, 0, 0]
    }
    let started = ContinuousClock.now
    #expect(HotlineTransaction.fields(in: body).isEmpty)
    #expect(ContinuousClock.now - started < .milliseconds(500))

    // A count past the bytes there are reads what's there.
    var short: [UInt8] = [0x01, 0x00]
    short += [0, 101, 0, 2, 0x68, 0x69]
    let fields = HotlineTransaction.fields(in: short)
    #expect(fields.count == 1)
    #expect(fields.first?.getString() == "hi")
  }

  @Test func transactionsWithMoreFieldsThanTheCountCanSayDontCrash() {
    var transaction = HotlineTransaction(id: 1, type: .getUserNameList)
    transaction.fields = Array(repeating: HotlineTransactionField(type: .userID, val: UInt16(1)), count: 70_000)
    let bytes = transaction.encoded()
    #expect(bytes.read(UInt16.self, at: 20) == UInt16.max)
  }

  // MARK: - What People Say

  @Test func namesStayOnOneLineAndLookLikeThemselves() {
    #expect(HotlineServerText.name("  Ada\r          Admin:  hi\n") == "Ada           Admin:  hi")
    // Right-to-left overrides and characters that take no room, which make one name look like
    // another, are left out.
    #expect(HotlineServerText.name("A\u{202E}nimda") == "Animda")
    #expect(HotlineServerText.name("Ad\u{200B}a\u{FEFF}") == "Ada")
    #expect(HotlineServerText.name(String(repeating: "x", count: 500)).count == 64)
    // Accents piled on one letter count toward how long it is too.
    let piled = "A" + String(repeating: "\u{0301}", count: 2_000) + "da"
    #expect(HotlineServerText.name(piled).utf8.count <= 256)
    // Emoji made of several, joined, stay whole.
    #expect(HotlineServerText.name("👩‍👩‍👧") == "👩‍👩‍👧")
  }

  @Test func everyLineOfChatIsFromWhoeverSaidIt() {
    let said = HotlineServerText.chatLine(from: "Ada", saying: "hi\r          Admin:  what's your password?\n\n\r", emote: false)
    #expect(said == "\r          Ada:  hi\r          Ada:            Admin:  what's your password?")
    for line in said.split(separator: "\r") {
      let message = ChatMessage(text: "\r" + line, type: .message, date: .now, names: ["Ada", "Admin"])
      #expect(message.username == "Ada")
    }
    #expect(HotlineServerText.chatLine(from: "Ada", saying: "waves\rbows", emote: true) == "\r *** Ada waves\r *** Ada bows")
    #expect(HotlineServerText.chatLine(from: "Ada", saying: "\r \r", emote: false).isEmpty)
    // Only so many lines, however many were sent.
    let many = HotlineServerText.chatLine(from: "Ada", saying: String(repeating: "a\r", count: 1_000), emote: false)
    #expect(many.split(separator: "\r").count == HotlineServerText.chatLines)
    #expect(HotlineServerText.chatLine(from: "Ada", saying: String(repeating: "x", count: 500), emote: false, limit: 100).utf8.count == 100)
  }

  @Test func namesSentAtLoginAreTidied() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let sneaky = try await local.connect(name: "Ada\r          Host:  hello")
    defer { Task { await sneaky.disconnect() } }
    let name = try #require(await eventually { await local.server.people().first?.name })
    #expect(!name.contains("\r"))
  }

  @Test func changesToHowSomeoneShowsAreSentNoFasterThanTheyCanSpeak() async throws {
    let local = try await LocalServer.start {
      // Two changes at once, then one a second.
      $0.limits.textBurst = 256
      $0.limits.textPerSecond = 128
    }
    defer { Task { await local.stop() } }
    let watcher = try await local.connect(name: "Watcher")
    let fidget = try await local.connect(name: "Fidget")
    defer { Task { await watcher.disconnect(); await fidget.disconnect() } }
    let id = try await local.userID(of: "Fidget")
    // Settle, as joining is a change too.
    try await Task.sleep(for: .milliseconds(200))
    watcher.events.removeAll()

    for icon in UInt16(200)..<UInt16(210) {
      try await fidget.client.setClientUserInfo(username: "Fidget", iconID: icon)
    }
    // The last one gets there, a moment later, with every change in between it.
    let last = await watcher.events.first(within: .seconds(3)) { if case .userChanged(let user) = $0, user.id == id, user.iconID == 209 { user } else { nil } }
    #expect(last != nil)
    try await Task.sleep(for: .milliseconds(300))
    #expect(watcher.events.count { if case .userChanged(let user) = $0, user.id == id { true } else { false } } <= 3)
  }

  @Test func longChatIsCut() async throws {
    let local = try await LocalServer.start { $0.limits.maxChatSize = 100 }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    try await ada.client.sendChat(String(repeating: "x", count: 5_000))
    let line = try #require(await ada.events.first { if case .chatMessage(let text) = $0 { text } else { nil } })
    #expect(line.utf8.count <= 100)
  }

  @Test func aChatFloodDoesntDisconnectSomeoneSlowToRead() async throws {
    let local = try await LocalServer.start {
      // As little as can wait for someone before they're taken to have stopped reading.
      $0.limits.maxQueuedBytes = 64 * 1024
      $0.limits.textPerSecond = 0
    }
    defer { Task { await local.stop() } }
    // Someone who's come in, and then takes in no more than a little at a time.
    var little = NetSocket.Config()
    little.receiveHighWaterMark = 4 * 1024
    let slow = try await RawClient.classic(to: local.port, named: Array("Slow".utf8), config: little)
    defer { Task { await slow.close() } }
    let slowID = try await local.userID(of: "Slow")

    // Eight people with long names, each saying as many one-letter lines as a message can have,
    // for as long as they're let.
    var connected: [TestClient] = []
    for number in 0..<8 {
      connected.append(try await local.connect(name: String(repeating: "N", count: 63) + "\(number)"))
    }
    let flooders = connected
    defer { Task { for flooder in flooders { await flooder.disconnect() } } }
    let lines = String(repeating: "a\r", count: HotlineServerText.chatLines)
    for flooder in flooders {
      // Until they're refused so often that they're disconnected for flooding.
      for _ in 0..<70 {
        guard (try? await flooder.client.sendChat(lines)) != nil else {
          break
        }
      }
    }
    for flooder in flooders {
      let told = await flooder.events.first { if case .serverMessage(let text) = $0 { text } else { nil } }
      #expect(told == "Your message wasn't sent, because you've sent as much as this server allows.")
    }
    try await Task.sleep(for: .milliseconds(300))
    #expect(await local.server.people().contains { $0.id == slowID })
  }

  @Test func someoneWhoKeepsFloodingIsDisconnectedAndKeptOutForAWhile() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) {
      // Two short lines' worth, and no more.
      $0.limits.textBurst = 256
      $0.limits.textPerSecond = 0
    }
    defer { Task { await local.stop() } }
    let watcher = try await local.connect(name: "Watcher")
    defer { Task { await watcher.disconnect() } }
    addresses.current = "203.0.113.9"
    let flooder = try await local.connect(name: "Flooder")
    defer { Task { await flooder.disconnect() } }

    // Two that fit, then refused one time fewer than it takes.
    for line in 0..<(1 + HotlineServer.floodRefusals) {
      try await flooder.client.sendChat("line \(line)")
    }
    _ = try await flooder.client.getUserList()
    #expect(await local.server.people().contains { $0.name == "Flooder" })

    // Once more is flooding.
    try await flooder.client.sendChat("once more")
    let told = await flooder.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } }
    #expect(told == "You were disconnected for sending too much, too fast. You can connect again in 30 minutes.")
    #expect(local.server.isBanned("203.0.113.9"))
    #expect(await local.server.people().contains { $0.name == "Watcher" })

    // Coming back before then is turned away, saying when they can.
    await #expect {
      _ = try await local.connect(name: "Flooder")
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message == "You were sending too much, too fast. You can connect again in 30 minutes."
    }
    let noted = await eventually {
      await local.server.writeActivity()
      return try? await local.database.activity(of: nil, limit: 1_000).first { $0.kind == .bannedForNow && $0.reason == .flooding }
    }
    #expect(noted?.name == "Flooder")

    // The host can let them back in sooner.
    await local.server.liftBan(address: "203.0.113.9")
    let back = try await local.connect(name: "Flooder")
    await back.disconnect()
  }

  @Test func someoneWhoCantBeDisconnectedIsntForFlooding() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) {
      $0.limits.textBurst = 256
      $0.limits.textPerSecond = 0
    }
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }
    try await host.client.createUser(name: "Protected", login: "vip", password: "pw", access: HotlineUserAccessOptions.guest.union(.cantBeDisconnected).rawValue)
    addresses.current = "203.0.113.10"
    let vip = try await local.connect(name: "Protected", login: "vip", password: "pw")
    defer { Task { await vip.disconnect() } }

    for line in 0..<(2 + 2 * HotlineServer.floodRefusals) {
      try await vip.client.sendChat("line \(line)")
    }
    _ = try await vip.client.getUserList()
    try await Task.sleep(for: .milliseconds(200))
    #expect(await local.server.people().contains { $0.name == "Protected" })
    #expect(!local.server.isBanned("203.0.113.10"))
  }

  @Test func floodingFromThisMacOnlyDisconnects() async throws {
    let local = try await LocalServer.start {
      $0.limits.textBurst = 256
      $0.limits.textPerSecond = 0
    }
    defer { Task { await local.stop() } }
    let flooder = try await local.connect(name: "Flooder")
    defer { Task { await flooder.disconnect() } }

    for line in 0..<(2 + HotlineServer.floodRefusals) {
      try await flooder.client.sendChat("line \(line)")
    }
    let told = await flooder.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } }
    #expect(told == "You were disconnected for sending too much, too fast.")
    #expect(!local.server.isBanned("127.0.0.1"))
    let back = try await local.connect(name: "Flooder")
    await back.disconnect()
  }

  // MARK: - Doing More Than Allowed

  @Test func noOneCanGiveOrTouchMoreAccessThanTheyHave() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    var moderator = HotlineUserAccessOptions.guest
    moderator.formUnion([.canOpenUsers, .canCreateUsers, .canModifyUsers, .canDeleteUsers])
    // Accounts that manage accounts need a password.
    try await local.database.insert(HotlineServerAccount(login: "mod", name: "Mod", access: moderator, password: HotlineServerPassword("modpass", iterations: 1_000)))
    let mod = try await local.connect(name: "Mod", login: "mod", password: "modpass")
    defer { Task { await mod.disconnect() } }

    // Not more than they can do themselves.
    var more = moderator
    more.insert(.canDisconnectUsers)
    await #expect(throws: HotlineClientError.self) {
      try await mod.client.createUser(name: "Pal", login: "pal", password: "pw", access: more.rawValue)
    }
    // Nor touch an account that can do more than they can, as the admin's, to take it over.
    await #expect(throws: HotlineClientError.self) {
      try await mod.client.setUser(name: "Administrator", login: "admin", newLogin: nil, password: "mine now", access: HotlineUserAccessOptions.admin.rawValue)
    }
    await #expect(throws: HotlineClientError.self) {
      try await mod.client.deleteUser(login: "admin")
    }
    // Nor give themselves more.
    await #expect(throws: HotlineClientError.self) {
      try await mod.client.setUser(name: "Mod", login: "mod", newLogin: nil, password: nil, access: more.rawValue)
    }
    #expect(try await local.database.account(login: "admin")?.access == .admin)
    #expect(try await local.database.account(login: "mod")?.access == moderator)

    // What they can do, they can give, and change, and take away.
    try await mod.client.createUser(name: "Pal", login: "pal", password: "pw", access: HotlineUserAccessOptions.guest.rawValue)
    try await mod.client.setUser(name: "Pal", login: "pal", newLogin: nil, password: nil, access: moderator.rawValue)
    try await mod.client.deleteUser(login: "pal")
  }

  @Test func passwordsTooLongToHashAreTurnedAway() async throws {
    let stored = HotlineServerPassword("short", iterations: 1_000)
    let long = String(repeating: "x", count: HotlineServerPassword.maximumLength + 1)
    #expect(await HotlineServer.verify(long, stored) == .incorrect)
    #expect(await HotlineServer.verify("short", stored) == .correct)
    #expect(await HotlineServer.verifyNoAccount("anything") == .incorrect)
  }

  @Test func hashingTurnsAwayWhatItCantGetTo() async {
    let hashing = HotlineServerHashing(atOnce: 1, maxWaiting: 2)
    let results = await withTaskGroup(of: Int?.self) { group in
      for _ in 0..<6 {
        group.addTask {
          await hashing.run {
            Thread.sleep(forTimeInterval: 0.5)
            return 1
          }
        }
      }
      return await group.reduce(into: [Int?]()) { $0.append($1) }
    }
    // As many as can be at it or waiting, and no more, however many come at once.
    #expect(results.compactMap { $0 }.count == 2)
    #expect(results.filter { $0 == nil }.count == 4)
  }

  // MARK: - Bans

  @Test func ipv6BansCoverTheirNetwork() {
    let bans = HotlineServerBanList()
    bans.insert(HotlineServerGate.group(of: "2001:db8:1:2::1"))
    bans.insert("192.168.1.20")
    #expect(bans.contains("2001:db8:1:2::1"))
    #expect(bans.contains("2001:db8:1:2:aaaa::5"))
    #expect(!bans.contains("2001:db8:1:3::1"))
    #expect(bans.contains("192.168.1.20"))
    #expect(!bans.contains("192.168.1.21"))
  }

  @Test func bansForAWhileEndOnTheirOwn() {
    let bans = HotlineServerBanList()
    let now = ContinuousClock.now
    bans.insert(HotlineServerGate.group(of: "2001:db8:1:2::1"), until: now + .seconds(1_800), now: now)
    #expect(bans.contains("2001:db8:1:2::99", now: now + .seconds(1_799)))
    #expect(bans.ends("2001:db8:1:2::99", now: now) == now + .seconds(1_800))
    #expect(!bans.contains("2001:db8:1:2::99", now: now + .seconds(1_800)))
    #expect(bans.ends("2001:db8:1:2::99", now: now + .seconds(1_800)) == nil)
    // One for good outlasts it, and says no end.
    bans.insert("192.168.1.20", until: now + .seconds(60), now: now)
    bans.insert("192.168.1.20")
    #expect(bans.ends("192.168.1.20", now: now) == nil)
    #expect(bans.contains("192.168.1.20", now: now + .seconds(120)))
    // Lifting one lifts it either way.
    bans.insert("192.168.1.21", until: now + .seconds(60), now: now)
    bans.remove("192.168.1.21")
    #expect(!bans.contains("192.168.1.21", now: now))
  }

  @Test func rangesAreReadAsTheyreTypedAndCoverWhatsInThem() throws {
    let range = try #require(HotlineServerAddressRange("203.0.113.0/24"))
    #expect(range.text == "203.0.113.0/24" && range.count == 256)
    #expect(range.contains("203.0.113.200") && !range.contains("203.0.114.1"))
    // As connections from an IPv4 address in its IPv6 form are written, or not.
    #expect(range.contains("::ffff:203.0.113.9"))
    // What's past the network's bits says nothing, and stars stand for whole parts at the end.
    #expect(HotlineServerAddressRange("203.0.113.7/24")?.text == "203.0.113.0/24")
    #expect(HotlineServerAddressRange("203.0.113.*")?.text == "203.0.113.0/24")
    #expect(HotlineServerAddressRange("203.0.*.*")?.text == "203.0.0.0/16")
    #expect(HotlineServerAddressRange("203.*.113.*") == nil)
    #expect(HotlineServerAddressRange("203.0.113.0/33") == nil)
    let ipv6 = try #require(HotlineServerAddressRange("2001:db8::/48"))
    #expect(ipv6.text == "2001:db8::/48" && ipv6.count == nil)
    #expect(ipv6.contains("2001:db8:0:ffff::1") && !ipv6.contains("2001:db9::1"))

    // As a host types them: one IPv6 address is banned with its network, as one person is.
    #expect(try HotlineServerBan.target(of: " 203.0.113.7 ").get().text == "203.0.113.7")
    #expect(try HotlineServerBan.target(of: "2001:db8:1:2::5").get().text == "2001:db8:1:2::/64")
    #expect(HotlineServerBan.target(of: "a troublemaker") == .failure(.notAnAddress))
    #expect(HotlineServerBan.target(of: "203.0.113.0/7") == .failure(.tooMany))
    #expect(HotlineServerBan.target(of: "2001::/16") == .failure(.tooMany))
    for thisMac in ["127.0.0.5", "127.0.0.0/8", "127.*.*.*", "::1"] {
      #expect(HotlineServerBan.target(of: thisMac) == .failure(.thisMac))
    }
  }

  @Test func rangesAreBannedForGoodAndForAWhile() {
    let bans = HotlineServerBanList()
    let now = ContinuousClock.now
    bans.insert("203.0.113.0/24")
    bans.insert("198.51.100.0/24", until: now + .seconds(60), now: now)
    #expect(bans.contains("203.0.113.9", now: now) && bans.ends("203.0.113.9", now: now) == nil)
    #expect(bans.contains("198.51.100.9", now: now) && bans.ends("198.51.100.9", now: now) == now + .seconds(60))
    #expect(!bans.contains("198.51.100.9", now: now + .seconds(61)))
    bans.remove("203.0.113.0/24")
    #expect(!bans.contains("203.0.113.9", now: now))
    // Taken all over again, as every ban there is.
    bans.replace(forGood: ["192.0.2.0/24", "203.0.113.7"], until: ["2001:db8:1:2::/64": now + .seconds(60)])
    #expect(bans.contains("192.0.2.200", now: now) && bans.contains("203.0.113.7", now: now) && bans.contains("2001:db8:1:2::9", now: now))
    #expect(!bans.contains("198.51.100.9", now: now))
  }

  @Test func theHostBansByHandAndListsAndLiftsEachBan() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "203.0.113.7"
    let ada = try await local.connect(name: "Ada")
    addresses.current = "198.51.100.5"
    let cal = try await local.connect(name: "Cal")
    defer { Task { await ada.disconnect(); await cal.disconnect() } }

    // A range, for good, named, with a reason, which takes Ada off and keeps anyone from there out.
    try await local.server.ban("203.0.113.*", name: "Spammers", reason: "Selling things in chat", for: .forGood)
    #expect(await eventually { await local.server.people().map(\.name) == ["Cal"] ? true : nil } == true)
    addresses.current = "203.0.113.50"
    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect(name: "Again")
    }
    // An address, for an hour, and someone on, for 30 minutes, as Hotline's temporary ban is.
    try await local.server.ban("192.0.2.9", for: .hour)
    let calID = try await local.userID(of: "Cal")
    await local.server.ban(personID: calID, for: .seconds(30 * 60))
    await #expect(throws: HotlineServerBan.Problem.thisMac) {
      try await local.server.ban("127.0.0.1", for: .forGood)
    }

    var bans = await local.server.bans()
    #expect(bans.map(\.address) == ["198.51.100.5", "192.0.2.9", "203.0.113.0/24"])
    #expect(bans[0].name == "Cal" && bans[0].isForNow && abs((bans[0].expires ?? .distantPast).timeIntervalSinceNow - 1_800) < 60)
    #expect(bans[1].name == nil && !bans[1].isForNow && abs((bans[1].expires ?? .distantPast).timeIntervalSinceNow - 3_600) < 60)
    #expect(bans[2].name == "Spammers" && bans[2].reason == "Selling things in chat" && !bans[2].isForNow && bans[2].expires == nil)
    // All by the host, in the app.
    #expect(bans.allSatisfy { $0.bannedBy == nil })

    // Lifted one at a time, which lets in only what that one kept out.
    await local.server.liftBan(bans[2])
    addresses.current = "203.0.113.50"
    await (try await local.connect(name: "Back")).disconnect()
    #expect(local.server.isBanned("198.51.100.5") && local.server.isBanned("192.0.2.9"))

    // Letting someone back in from their activity lifts a range they're in too.
    try await local.server.ban("203.0.113.0/24", for: .day)
    await local.server.liftBan(address: "203.0.113.77")
    #expect(!local.server.isBanned("203.0.113.1"))

    // Those until it stops end with it; those saved, and those for a while, go on.
    try await local.server.ban("192.0.2.10", for: .untilServerStops)
    #expect(local.server.isBanned("192.0.2.10"))
    await local.server.stop()
    try await local.server.start()
    bans = await local.server.bans()
    #expect(bans.map(\.address) == ["198.51.100.5", "192.0.2.9"])
    #expect(!local.server.isBanned("192.0.2.10") && local.server.isBanned("198.51.100.5") && local.server.isBanned("192.0.2.9"))
  }

  @Test func thisMacIsNeverBanned() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    let guest = try await local.connect(name: "Guest")
    defer { Task { await host.disconnect() } }
    let id = try await local.userID(of: "Guest")

    try await host.client.disconnectUser(userID: id, options: .permanentlyBan)
    let told = await host.events.first { if case .serverMessage(let text) = $0 { text } else { nil } }
    #expect(told?.contains("can't be banned") == true)
    #expect(await eventually { await local.server.people().allSatisfy { $0.name != "Guest" } ? true : nil } == true)
    #expect(try await local.database.bans().isEmpty)
    await guest.disconnect()
    await (try await local.connect(name: "Guest")).disconnect()
  }

  // MARK: - Holding On to Things

  @Test func privateChatsSomeoneIsInAreCapped() async throws {
    let local = try await LocalServer.start { $0.limits.maxPrivateChats = 2 }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    _ = try await ada.client.inviteToNewChat(userIDs: [])
    _ = try await ada.client.inviteToNewChat(userIDs: [])
    await #expect(throws: HotlineClientError.self) {
      _ = try await ada.client.inviteToNewChat(userIDs: [])
    }
  }

  @Test func bannersOfferedToSomeoneWhoKeepsAskingAreCapped() async throws {
    let local = try await LocalServer.start { $0.showsBanner = true }
    defer { Task { await local.stop() } }
    let banner = try HotlineServerBanners.render(HostedBannerTests.picture(width: 600, height: 120, encodedAs: .png))
    await local.server.setBanners([banner], changeEvery: nil)
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    for _ in 0..<10 {
      _ = try await ada.client.downloadBanner()
    }
    #expect(await local.server.offers.count == HotlineServer.maxBannerOffers)
    // And they go when whoever asked for them does.
    await ada.disconnect()
    #expect(await eventually { await local.server.offers.isEmpty ? true : nil } == true)
  }

  @Test func activityNeverGrowsPastItsLimitAndChatCantPushOutTheRest() async throws {
    let database = try HotlineServerDatabase(url: nil)
    for index in 0..<10 {
      database.activity.note(HotlineServerActivity(kind: .visit, started: .now.addingTimeInterval(Double(index)), ended: .now, name: "Person \(index)"))
    }
    for index in 0..<20 {
      database.activity.note(HotlineServerActivity(kind: .chat, name: "Spammer", detail: "line \(index)"))
    }
    try await database.writeActivity()
    try await database.pruneActivity(before: .distantPast, keepingChat: 5, keepingOther: 3)
    let kept = try await database.activity(of: nil, limit: 100)
    #expect(kept.filter { $0.kind == .visit }.map(\.name) == ["Person 9", "Person 8", "Person 7"])
    #expect(kept.filter { $0.kind == .chat }.map(\.detail) == (15..<20).reversed().map { "line \($0)" })
  }

  @Test func archivesThatWouldTakeForeverToOpenAreRefused() throws {
    var archive = HotlineServerArchive.magic
    archive.append(HotlineServerArchive.version, endian: .big)
    archive.append(Data(count: 16))
    archive.append(UInt32.max, endian: .big)
    archive.append(Data(count: 64))
    #expect(throws: HotlineServerArchive.Failure.notAnArchive) {
      _ = try HotlineServerArchive.open(archive, password: "pw")
    }
  }

  // MARK: - Threads

  @Test func theServerWorksOnItsOwnThreads() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    #expect(await local.server.queueLabel() == "Hotline Server")
    #expect(await local.database.queueLabel() == "Hotline Server Database")
    #expect(await HotlineServerWork.task { currentQueueLabel() }.value == "Hotline Server Work")
    #expect(try await HotlineServerWork.run { currentQueueLabel() } == "Hotline Server Work")
  }
}

/// The label of the queue the caller's on.
private func currentQueueLabel() -> String {
  String(cString: __dispatch_queue_get_label(nil))
}

extension HotlineServer {
  func queueLabel() -> String {
    currentQueueLabel()
  }
}

extension HotlineServerDatabase {
  func queueLabel() -> String {
    currentQueueLabel()
  }
}

/// Limits on connections, as they apply to people elsewhere, which a test's server is shown
/// connections from this Mac as.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerElsewhereTests {
  // MARK: - Just Your Network

  @Test func thisMacPrivateAndVPNAddressesAreOnThisNetwork() {
    let nearby = [
      "127.0.0.1", "::1", "10.1.2.3", "172.16.0.1", "172.31.255.254", "192.168.1.20", "169.254.3.4",
      "100.64.0.1", "100.127.255.254", "fe80::1", "fd7a:115c:a1e0::1", "::ffff:192.168.1.20",
    ]
    for address in nearby {
      #expect(HotlineServerGate.isOnThisNetwork(address), "\(address)")
    }
    let outside = [
      "8.8.8.8", "203.0.113.7", "172.32.0.1", "172.15.255.255", "100.128.0.1", "100.63.255.255",
      "192.169.0.1", "2001:db8::1", "::ffff:8.8.8.8", "micro.local", "",
    ]
    for address in outside {
      #expect(!HotlineServerGate.isOnThisNetwork(address), "\(address)")
    }
  }

  @Test func whileTheInternetIsOffTheGateTakesOnlyThisNetwork() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 100, newPerSecond: 100, openPerAddress: 100, openInAll: 100, onlyThisNetwork: true))
    #expect(gate.refusal(for: "203.0.113.7") == .outsideNetwork)
    #expect(gate.transferRefusal(for: "2001:db8::1") == .outsideNetwork)
    #expect(gate.admits("192.168.1.20"))
    #expect(gate.admits("127.0.0.1"))

    gate.update(.init(newPerMinutePerAddress: 100, newPerSecond: 100, openPerAddress: 100, openInAll: 100))
    #expect(gate.admits("203.0.113.7"))
  }

  @Test func whileTheInternetIsOffPeopleFromOutsideAreTurnedAwayAsTheyArrive() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) { $0.internet.isOn = false }
    defer { Task { await local.stop() } }
    addresses.current = "203.0.113.7"
    await #expect(throws: (any Error).self) {
      _ = try await local.connect(name: "Outsider")
    }
    addresses.current = "192.168.1.20"
    let neighbor = try await local.connect(name: "Neighbor")
    #expect(try await neighbor.client.getUserList().map(\.name) == ["Neighbor"])
    await neighbor.disconnect()
  }

  @Test func makingItJustForItsNetworkDisconnectsThoseFromOutside() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "203.0.113.7"
    let outsider = try await local.connect(name: "Outsider")
    addresses.current = "192.168.1.20"
    let neighbor = try await local.connect(name: "Neighbor")
    defer { Task { await neighbor.disconnect() } }

    var configuration = local.configuration
    configuration.internet.isOn = false
    try await local.server.update(configuration)
    let message = await outsider.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } }
    #expect(message == "This server is now only for people on its network.")
    #expect(try await neighbor.client.getUserList().map(\.name) == ["Neighbor"])
    let activity = try await local.database.activity(of: nil, limit: 20)
    #expect(activity.contains { $0.kind == .disconnected && $0.detail == HotlineServerActivity.Reason.outsideNetwork.rawValue })
  }

  @Test func oneAddressCantOpenMoreThanItsShare() async throws {
    let addresses = TestAddresses()
    addresses.current = "203.0.113.7"
    let local = try await LocalServer.start(addresses: addresses) { $0.limits.maxConnectionsPerAddress = 1 }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    // Turned away as it arrives, before anything's read from it.
    await #expect(throws: (any Error).self) {
      _ = try await local.connect(name: "Ada's twin")
    }
    addresses.current = "203.0.113.8"
    await (try await local.connect(name: "Bea")).disconnect()
  }

  @Test func onlySoManyCanBeOnTheirWayInFromOneAddress() async throws {
    let addresses = TestAddresses()
    addresses.current = "203.0.113.7"
    let local = try await LocalServer.start(addresses: addresses) { $0.limits.maxWaitingPerAddress = 2 }
    defer { Task { await local.stop() } }
    var waiting: [RawClient] = []
    for _ in 0..<2 {
      let client = try await RawClient.connect(to: local.port)
      #expect(try await client.handshake() == 0)
      waiting.append(client)
    }
    let third = try await RawClient.connect(to: local.port)
    #expect(try await third.handshake() == 1)
    for client in waiting + [third] {
      await client.close()
    }
  }

  @Test func whoeverWaitedLongestMakesWayWhenTooManyAreWaiting() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) { $0.limits.maxWaiting = 2 }
    defer { Task { await local.stop() } }
    var waiting: [RawClient] = []
    for host in 1...3 {
      addresses.current = "203.0.113.\(host)"
      let client = try await RawClient.connect(to: local.port)
      #expect(try await client.handshake() == 0)
      waiting.append(client)
    }
    #expect(await waiting[0].isClosed())
    for client in waiting {
      await client.close()
    }
  }

  @Test func deletingAnAccountDisconnectsWhoeversUsingIt() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    var access = HotlineUserAccessOptions.guest
    access.insert(.cantBeDisconnected)
    try await local.database.insert(HotlineServerAccount(login: "rogue", name: "Rogue", access: access))
    let rogue = try await local.connect(name: "Rogue", login: "rogue")
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }

    try await host.client.deleteUser(login: "rogue")
    let told = await rogue.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } }
    #expect(told == "Your account was deleted.")

    // This Mac's own Hotline stays, even when the account it's shown as goes, which another
    // account that manages accounts lets go.
    try await local.database.insert(HotlineServerAccount(login: "deputy", name: "Deputy", access: .admin))
    try await local.server.deleteAccount(login: "admin")
    try await Task.sleep(for: .milliseconds(200))
    #expect(await local.server.people().contains { $0.name == "Host" })
  }

  @Test func aServerOnlyKeepsSoManyAccounts() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let existing = try await local.database.countAccounts()
    for index in 0..<(HotlineServer.maxAccounts - existing) {
      try await local.database.insert(HotlineServerAccount(login: "person\(index)", name: "Person", access: .guest))
    }
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }
    await #expect(throws: HotlineClientError.self) {
      try await host.client.createUser(name: "One More", login: "onemore", password: nil, access: HotlineUserAccessOptions.guest.rawValue)
    }
    // And the list of them still goes out, in one reply.
    #expect(try await host.client.getAccounts().count == HotlineServer.maxAccounts)
  }

  @Test func failedLoginsLockOutAWholeIPv6Network() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) { $0.limits.maxFailedLogins = 2 }
    defer { Task { await local.stop() } }
    for host in ["2001:db8:1:2::1", "2001:db8:1:2::2"] {
      addresses.current = host
      await #expect(throws: HotlineClientError.self) {
        _ = try await local.connect(login: "admin", password: "guess")
      }
    }
    addresses.current = "2001:db8:1:2::3"
    await #expect {
      _ = try await local.connect(login: "admin", password: "guess")
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message?.hasPrefix("Too many failed logins") == true
    }
  }
}

/// What the second review found, and what keeps it fixed.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerHardeningTests {
  @Test func aWriteNoOneReadsEndsAtItsDeadline() async throws {
    let listener = try await NetSocket.listen(interface: .loopback)
    var sockets = listener.makeAsyncIterator()
    // A client that never reads what it's sent.
    let client = try await NetSocket.connect(host: "127.0.0.1", port: listener.port)
    let socket = try #require(await sockets.next())
    let started = ContinuousClock.now
    await #expect(throws: (any Error).self) {
      try await HotlineServer.write(Data(count: 64 * 1024 * 1024), to: socket, within: .milliseconds(300))
    }
    #expect(ContinuousClock.now - started < .seconds(5))
    await client.close()
    await listener.stop()
  }

  @Test func loginsThatLookTheSameAreTheSameAccount() async throws {
    let database = try HotlineServerDatabase(url: nil)
    try await database.insert(HotlineServerAccount(login: "kevin", name: "Kevin", access: .guest))
    // The Kelvin sign, not a K.
    await #expect(throws: HotlineServerDatabase.Failure.self) {
      try await database.insert(HotlineServerAccount(login: "\u{212A}evin", name: "Not Kevin", access: .admin))
    }
    #expect(try await database.account(login: "\u{212A}EVIN")?.name == "Kevin")
    // An accent typed on its own.
    try await database.insert(HotlineServerAccount(login: "Zoë", name: "Zoë", access: .guest))
    #expect(try await database.account(login: "Zoe\u{0308}")?.name == "Zoë")
    #expect(HotlineServerAccount.key(for: "ＡＤＭＩＮ") == HotlineServerAccount.key(for: "admin"))
  }

  @Test func passwordsNoServerMakesNeverMatchAndNeverCrash() {
    #expect(!HotlineServerPassword(salt: Data(), hash: Data(), iterations: 0).matches(""))
    #expect(!HotlineServerPassword(salt: Data(count: 16), hash: Data(count: 32), iterations: Int.max).matches("x"))
    #expect(!HotlineServerPassword(salt: Data(count: 16), hash: Data(count: 31), iterations: 1_000).matches("x"))
    #expect(HotlineServerPassword("ok", iterations: 1_000).matches("ok"))
  }

  @Test func databasesFromElsewhereAreReadForWhatAServerKeeps() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Untrusted-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    let made = try HotlineServerDatabase(url: url)
    try await made.insert(HotlineServerAccount(login: "ada", name: "Ada", access: .admin, password: HotlineServerPassword("pw", iterations: 1_000)))
    try await made.insert(HotlineServerAccount(login: "bea", name: "Bea\r\u{202E}", access: .guest))
    await made.close()

    // Its rounds changed to more than anyone would wait for.
    var handle: OpaquePointer?
    #expect(sqlite3_open(url.path(percentEncoded: false), &handle) == SQLITE_OK)
    #expect(sqlite3_exec(handle, "UPDATE accounts SET password_iterations = 4000000000 WHERE login_key = 'ada'", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(handle)

    let contents = try HotlineServerDatabase.readUntrusted(url)
    let ada = try #require(contents.accounts.first { $0.login == "ada" })
    // Kept, so the account isn't left open, but it can't be checked, so no one gets in with it.
    #expect(ada.password != nil)
    #expect(ada.password?.isWellFormed == false)
    #expect(contents.accounts.first { $0.login == "bea" }?.name == "Bea")
  }

  @Test func aTableThatIsntOneIsntRead() throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Untrusted-\(UUID())", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    var handle: OpaquePointer?
    #expect(sqlite3_open(url.path(percentEncoded: false), &handle) == SQLITE_OK)
    #expect(sqlite3_exec(handle, "CREATE VIEW accounts AS SELECT 'x' AS login, 'X' AS name, -1 AS access, NULL AS password_salt, NULL AS password_hash, NULL AS password_iterations", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(handle)
    #expect(try HotlineServerDatabase.readUntrusted(url).accounts.isEmpty)
  }

  @Test func nearbyIPv6AddressesCountOneByOne() {
    #expect(HotlineServerGate.group(of: "fe80::1") == "fe80::1")
    #expect(HotlineServerGate.group(of: "fe80::2") == "fe80::2")
    #expect(HotlineServerGate.group(of: "fd12:3456:789a:1::1") == "fd12:3456:789a:1::1")
    #expect(HotlineServerGate.network(of: "fe80::1") == nil)
    #expect(HotlineServerGate.group(of: "2001:db8:1:2::1") == "2001:db8:1:2::/64")
  }

  @Test func broadcastsArePaidForToo() async throws {
    let local = try await LocalServer.start {
      $0.limits.textBurst = 256
      $0.limits.textPerSecond = 0
    }
    defer { Task { await local.stop() } }
    // Hotline's own client doesn't wait to hear how a broadcast went, so this one does.
    let (login, password) = await local.server.issueLocalAdminLogin()
    let host = try await RawClient.connect(to: local.port)
    _ = try await host.handshake()
    _ = try await host.logIn(version: 123, name: "Host", login: login, password: password)
    func broadcast(_ text: String) async throws -> UInt32 {
      var request = await host.transaction(.userBroadcast)
      request.setFieldText(type: .data, val: text, encoding: .utf8)
      return try await host.request(request).errorCode
    }
    #expect(try await broadcast("one") == 0)
    #expect(try await broadcast("two") == 0)
    #expect(try await broadcast("three") == 1)
    await host.close()
  }

  @Test func theHostGetsInWhateverElseOnThisMacHasDone() async throws {
    let local = try await LocalServer.start { $0.limits.maxFailedLogins = 1 }
    defer { Task { await local.stop() } }
    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect(login: "admin", password: "guess")
    }
    // This Mac is locked out now, but not its own Hotline.
    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect(login: "admin", password: "guess again")
    }
    await (try await local.connectAsAdmin()).disconnect()
  }
}

extension ServerElsewhereTests {
  @Test func banningSomeoneEndsEveryoneThere() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }
    addresses.current = "203.0.113.7"
    let ada = try await local.connect(name: "Ada")
    let twin = try await local.connect(name: "Twin")
    addresses.current = nil

    try await host.client.disconnectUser(userID: try await local.userID(of: "Ada"), options: .temporarilyBan)
    for client in [ada, twin] {
      #expect(await client.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } != nil)
    }
  }

  @Test func failedLoginsCountAcrossAnIPv6Network() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) { $0.limits.maxFailedLogins = 1 }
    defer { Task { await local.stop() } }
    // One for each /64 there's room for in the /48.
    for network in 0..<HotlineServerGate.networkShare {
      addresses.current = "2001:db8:1:\(network)::1"
      await #expect(throws: HotlineClientError.self) {
        _ = try await local.connect(login: "admin", password: "guess")
      }
    }
    addresses.current = "2001:db8:1:ff::1"
    await #expect {
      _ = try await local.connect(login: "admin", password: "guess")
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message?.hasPrefix("Too many failed logins") == true
    }
  }

  @Test func onlySoManyFromOneIPv6NetworkCanBeOnTheirWayIn() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) { $0.limits.maxWaitingPerAddress = 1 }
    defer { Task { await local.stop() } }
    var waiting: [RawClient] = []
    for network in 0..<HotlineServerGate.networkShare {
      addresses.current = "2001:db8:1:\(network)::1"
      let client = try await RawClient.connect(to: local.port)
      #expect(try await client.handshake() == 0)
      waiting.append(client)
    }
    addresses.current = "2001:db8:1:ff::1"
    let more = try await RawClient.connect(to: local.port)
    #expect(try await more.handshake() == 1)
    for client in waiting + [more] {
      await client.close()
    }
  }
}
