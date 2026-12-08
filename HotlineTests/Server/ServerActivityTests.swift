import Foundation
import Network
import NetSocket
import SQLite3
import Testing
@testable import Hotline

/// What a server keeps of what happens on it, for its host to look back on: who came and went,
/// who was turned away, what admins did, and only while it's recorded, the chat.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerActivityTests {
  @Test func howLongItsBeenOnIsSaidOnceItsBeenAMinute() {
    let started = Date(timeIntervalSinceReferenceDate: 815_000_000.123_456)
    #expect(HostActivityText.uptime(since: started, at: started) == nil)
    #expect(HostActivityText.uptime(since: started, at: started.addingTimeInterval(30)) == nil)
    // A minute counted from when it started is one, whatever the clock's arithmetic makes of it.
    #expect(HostActivityText.uptime(since: started, at: started.addingTimeInterval(60)) == "1 minute")
    #expect(HostActivityText.uptime(since: started, at: started.addingTimeInterval(60 - 1e-6)) == "1 minute")
    #expect(HostActivityText.uptime(since: started, at: started.addingTimeInterval(240)) == "4 minutes")
    #expect(HostActivityText.uptime(since: started, at: started.addingTimeInterval(7_200)) == "2 hours")
  }

  @Test func visitsAreKeptWithWhoTheyWereAndHowLong() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada", icon: 191)
    let guest = HotlineServerVisitor.address("127.0.0.1")

    let visit = try #require(await written(local, of: guest) { $0.kind == .visit })
    #expect(visit.name == "Ada")
    #expect(visit.iconID == 191)
    #expect(visit.address == "127.0.0.1")
    #expect(visit.ended == nil)
    #expect((visit.clientVersion ?? 0) > 0)
    #expect(visit.isSecure == false)

    await ada.disconnect()
    #expect(await written(local, of: guest) { $0.kind == .visit && $0.ended != nil } != nil)
    // Who they are now, as the people on show it, is who their activity's by.
    #expect(await local.server.people().isEmpty)
  }

  @Test func connectionsTurnedAwayAreCountedTogether() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) { $0.limits.newConnectionsPerMinutePerAddress = 2 }
    defer { Task { await local.stop() } }
    addresses.current = "203.0.113.7"
    var sockets: [RawClient] = []
    for _ in 0..<6 {
      if let client = try? await RawClient.connect(to: local.port) {
        sockets.append(client)
      }
    }
    defer { Task { for socket in sockets { await socket.close() } } }

    let flood = HotlineServerVisitor.address("203.0.113.7")
    let turnedAway = try #require(await written(local, of: flood) { $0.kind == .turnedAway && $0.count == 4 })
    #expect(turnedAway.reason == .tooOften)
    #expect(turnedAway.address == "203.0.113.7")
    #expect(try await local.database.activity(of: flood).count { $0.kind == .turnedAway } == 1)
  }

  @Test func failedLoginsAreCountedByWhatWasTried() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "198.51.100.4"
    for _ in 0..<3 {
      _ = try? await local.connect(name: "Guesser", login: "admin", password: "guess")
    }
    let guesser = HotlineServerVisitor.address("198.51.100.4")
    let failed = try #require(await written(local, of: guesser) { $0.kind == .failedLogin && $0.count == 3 })
    #expect(failed.detail == "admin")
  }

  @Test func privateMessagesAreCountedButNeverKept() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "192.0.2.1"
    let ada = try await local.connect(name: "Ada")
    addresses.current = "192.0.2.2"
    let bea = try await local.connect(name: "Bea")
    defer { Task { await ada.disconnect(); await bea.disconnect() } }
    let beaID = try await local.userID(of: "Bea")

    for index in 1...3 {
      try await ada.client.sendInstantMessage("secret \(index)", to: beaID)
    }
    let ada192 = HotlineServerVisitor.address("192.0.2.1")
    let messages = try #require(await written(local, of: ada192) { $0.kind == .privateMessages && $0.count == 3 })
    #expect(messages.name == "Ada")
    // Neither what was said, nor to whom.
    let everything = try await local.database.activity(of: nil, limit: 1_000)
    #expect(!everything.contains { ($0.detail ?? "").contains("secret") })
    #expect(!everything.contains { $0.kind == .privateMessages && $0.detail != nil })
  }

  @Test func chatIsKeptOnlyWhileItsRecorded() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let guest = HotlineServerVisitor.address("127.0.0.1")

    try await ada.client.sendChat("before")
    _ = await ada.events.first { if case .chatMessage(let text) = $0, text.contains("before") { text } else { nil } }

    var configuration = local.configuration
    configuration.recordsChat = true
    try await local.server.update(configuration)

    try await ada.client.sendChat("after")
    let line = try #require(await written(local, of: guest) { $0.kind == .chat })
    #expect(line.detail == "after")
    #expect(line.name == "Ada")
    #expect(try await local.database.activity(of: nil, limit: 1_000).contains { $0.detail == "before" } == false)

    // No one's told in the chat, coming in, or as it stops: they hear only what's said.
    let bea = try await local.connect(name: "Bea")
    defer { Task { await bea.disconnect() } }
    configuration.recordsChat = false
    try await local.server.update(configuration)
    try await ada.client.sendChat("hello")
    #expect(await bea.events.first { if case .chatMessage(let text) = $0, text.contains("hello") { text } else { nil } } != nil)
    // What's said is all that's come: no line saying it's recorded, which would have come first.
    #expect(bea.events.count { if case .chatMessage = $0 { true } else { false } } == 1)
    #expect(ada.events.count { if case .chatMessage(let text) = $0 { text.contains("recorded") } else { false } } == 0)
  }

  @Test func nothingIsKeptWhileActivityIsKeptForNoTime() async throws {
    let local = try await LocalServer.start {
      $0.activityDays = 0
      $0.recordsChat = true
    }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    try await ada.client.sendChat("not kept")
    _ = await ada.events.first { if case .chatMessage(let text) = $0, text.contains("not kept") { text } else { nil } }

    await local.server.writeActivity()
    #expect(try await local.database.activity(of: nil, limit: 1_000).isEmpty)
  }

  @Test func renamesOneAfterAnotherAreCountedTogether() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    try await ada.client.setClientUserInfo(username: "Bee", iconID: 128, options: [], autoresponse: nil)
    _ = await eventually { await local.server.people().first { $0.name == "Bee" } }
    try await ada.client.setClientUserInfo(username: "B", iconID: 128, options: [], autoresponse: nil)

    let guest = HotlineServerVisitor.address("127.0.0.1")
    let renamed = try #require(await written(local, of: guest) { $0.kind == .renamed && $0.count == 2 })
    #expect(renamed.name == "B")
    #expect(renamed.detail == "Ada")
  }

  @Test func whatAdminsDoIsKeptWithWhoDidIt() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin(name: "Dustin")
    defer { Task { await host.disconnect() } }
    addresses.current = "203.0.113.20"
    _ = try await local.connect(name: "Ada")
    let adaID = try await local.userID(of: "Ada")

    try await host.client.disconnectUser(userID: adaID, options: .temporarilyBan, name: "Ada")
    let ada = HotlineServerVisitor.address("203.0.113.20")
    // For 30 minutes, as Hotline's temporary ban is, which is noted as a ban for a while.
    let banned = try #require(await written(local, of: ada) { $0.kind == .bannedForAWhile })
    #expect(banned.detail == "1800")
    #expect(banned.actor == HotlineServerVisitor.host)
    #expect(banned.actorName == "Dustin")
    #expect(banned.name == "Ada")
    // Among what the admin did too.
    #expect(try await local.database.activity(of: HotlineServerVisitor.host).contains { $0.id == banned.id })

    try await host.client.createUser(name: "Bea", login: "bea", password: "hunter2", access: HotlineUserAccessOptions.guest.rawValue)
    let made = try #require(await written(local, of: HotlineServerVisitor.account("bea")) { $0.kind == .accountCreated })
    #expect(made.detail == "bea")
    #expect(made.actor == HotlineServerVisitor.host)
    // An account no one's come in with yet isn't among who's been seen.
    let seen = try await local.database.visitors(since: .distantPast)
    #expect(!seen.contains { $0.id == HotlineServerVisitor.account("bea") })
  }

  @Test func theHostCanBanSomeoneWhosLeftAndLetThemBackIn() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "203.0.113.9"
    let ada = try await local.connect(name: "Ada")
    await ada.disconnect()
    let visitor = HotlineServerVisitor.address("203.0.113.9")
    _ = await written(local, of: visitor) { $0.kind == .visit && $0.ended != nil }

    await local.server.ban(visitor: visitor, address: "203.0.113.9", name: "Ada", for: nil)
    #expect(local.server.isBanned("203.0.113.9"))
    #expect(try await local.database.bans().map(\.address) == ["203.0.113.9"])
    let banned = try #require(await written(local, of: visitor) { $0.kind == .bannedForGood })
    #expect(banned.actor == HotlineServerVisitor.host)
    #expect(banned.actorName == nil)
    await #expect(throws: (any Error).self) {
      _ = try await local.connect(name: "Ada again")
    }

    await local.server.liftBan(address: "203.0.113.9", visitor: visitor, name: "Ada")
    #expect(!local.server.isBanned("203.0.113.9"))
    #expect(await written(local, of: visitor) { $0.kind == .unbanned } != nil)
    let back = try await local.connect(name: "Ada")
    await back.disconnect()
  }

  @Test func theHostCanBanSomeoneOnForAWeekWithAReason() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "203.0.113.9"
    let ada = try await local.connect(name: "Ada")
    let visitor = HotlineServerVisitor.address("203.0.113.9")

    await local.server.ban(visitor: visitor, address: "203.0.113.9", name: "Ada", for: .seconds(7 * 86_400), reason: "Spamming the board")
    #expect(await ada.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } == "You were banned for 1 week: “Spamming the board”")
    let ban = try #require(try await local.database.bans().first)
    #expect(ban.reason == "Spamming the board" && ban.bannedBy == nil)
    #expect(abs((ban.expires ?? .distantPast).timeIntervalSinceNow - 7 * 86_400) < 60)
    let banned = try #require(await written(local, of: visitor) { $0.kind == .bannedForAWhile })
    #expect(banned.detail == "604800")
  }

  @Test func everyoneSaysHowManyHaveBeenSeenAndAreConnected() {
    #expect(HostActivityText.everyone(seen: 6, connected: 0) == "6 people seen · nobody is connected right now")
    #expect(HostActivityText.everyone(seen: 6, connected: 1) == "6 people seen · 1 person connected")
    #expect(HostActivityText.everyone(seen: 1, connected: 3) == "1 person seen · 3 people connected")
    #expect(HostActivityText.everyone(seen: 6, connected: nil) == "6 people seen · your server's off")
  }

  @Test func daysAreHeadedTodayYesterdayOrByTheirDate() throws {
    let calendar = Calendar(identifier: .gregorian)
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 10)))
    func date(_ days: Int) throws -> Date {
      try #require(calendar.date(byAdding: .day, value: days, to: now))
    }
    let full = Date.FormatStyle.dateTime.weekday(.wide).month(.wide).day()
    // Today and yesterday say which they are, with the date beside.
    #expect(HostActivityText.heading(of: now, now: now, calendar: calendar) == ("Today", now.formatted(full)))
    let yesterday = try date(-1)
    #expect(HostActivityText.heading(of: yesterday, now: now, calendar: calendar) == ("Yesterday", yesterday.formatted(full)))
    // Days before are their date, with the year when it isn't this one.
    let friday = try date(-4)
    #expect(HostActivityText.heading(of: friday, now: now, calendar: calendar) == (friday.formatted(full), nil))
    let lastYear = try date(-400)
    #expect(HostActivityText.heading(of: lastYear, now: now, calendar: calendar) == (lastYear.formatted(full.year()), nil))
  }

  @Test func addressesThatOnlyScannedAreToldApartFromPeople() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    // Something that isn't a Hotline app, from two places, as a scan of the internet is.
    for place in ["198.51.100.1", "198.51.100.2"] {
      addresses.current = place
      let scanner = try await RawClient.connect(to: local.port)
      try await scanner.socket.write(Data("GET / HTTP/1.1\r\n\r\n".utf8))
      #expect(await written(local, of: HotlineServerVisitor.address(place)) { $0.kind == .turnedAway && $0.reason == .notHotline } != nil)
      await scanner.close()
    }
    // And someone who is.
    addresses.current = "192.0.2.10"
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    _ = await written(local, of: HotlineServerVisitor.address("192.0.2.10")) { $0.kind == .visit }

    let seen = try await local.database.visitors(since: .distantPast)
    let scanned = seen.filter(\.onlyScanned)
    #expect(Set(scanned.compactMap(\.address)) == ["198.51.100.1", "198.51.100.2"])
    #expect(scanned.allSatisfy { $0.scans == 1 && $0.turnedAway == 1 })
    #expect(seen.first { $0.address == "192.0.2.10" }?.onlyScanned == false)
  }

  @MainActor
  @Test func scansOneAfterAnotherAreFoldedIntoOneRow() {
    let now = Date.now
    func scan(_ id: Int64, from address: String, count: Int = 1, started: TimeInterval, ended: TimeInterval? = nil) -> HotlineServerActivity {
      HotlineServerActivity(
        id: id, kind: .turnedAway, visitor: HotlineServerVisitor.address(address), started: now - started, ended: now - (ended ?? started),
        address: address, detail: "notHotline", count: count
      )
    }
    let visit = HotlineServerActivity(id: 6, kind: .visit, visitor: HotlineServerVisitor.address("192.0.2.10"), started: now, address: "192.0.2.10")
    let banned = HotlineServerActivity(id: 3, kind: .turnedAway, visitor: HotlineServerVisitor.address("192.0.2.11"), started: now - 200, ended: now - 200, address: "192.0.2.11", detail: "banned")
    let entries = [visit, scan(5, from: "198.51.100.1", started: 100), scan(4, from: "198.51.100.2", count: 2, started: 130, ended: 110), banned, scan(2, from: "198.51.100.3", started: 300)]
    func shown(_ rows: [HostActivityModel.Row]) -> [String] {
      rows.map { row in
        switch row {
        case .entry(let entry):
          "\(entry.id)"
        case .scans(let entries, let isOpen):
          "scans " + entries.map { "\($0.id)" }.joined(separator: ",") + (isOpen ? " open" : "")
        }
      }
    }

    // Two or more one after another are one row, and one alone is its own.
    #expect(shown(HostActivityModel.rows(of: entries, folding: true)) == ["6", "scans 5,4", "3", "2"])
    // Open, each is shown under it.
    #expect(shown(HostActivityModel.rows(of: entries, folding: true, open: [5])) == ["6", "scans 5,4 open", "5", "4", "3", "2"])
    // One person's activity isn't folded.
    #expect(shown(HostActivityModel.rows(of: entries, folding: false)) == ["6", "5", "4", "3", "2"])

    // Said by how many addresses, how many times, and over how long.
    let line = HostActivityText.scans([entries[1], entries[2]])
    #expect(line.title == "2 addresses were turned away 3 times")
    #expect(line.subtitle == "Not Hotline clients, most likely automated scans · In under a minute")
    #expect(HostActivityText.scans([scan(8, from: "198.51.100.9", started: 900), scan(7, from: "198.51.100.9", started: 2_000)]).title == "1 address was turned away 2 times")
    #expect(HostActivityText.scans([entries[1], entries[4]]).title == "2 addresses were turned away")
  }

  @Test func everyoneSeenIsSummedUp() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) { $0.limits.newConnectionsPerMinutePerAddress = 1 }
    defer { Task { await local.stop() } }
    addresses.current = "192.0.2.10"
    let first = try await local.connect(name: "Ada")
    await first.disconnect()
    try await Task.sleep(for: .milliseconds(100))
    // The same place again soon after, under another name, is turned away, as it's once a minute.
    _ = try? await local.connect(name: "Ace")
    let place = HotlineServerVisitor.address("192.0.2.10")
    _ = await written(local, of: place) { $0.kind == .turnedAway }

    let seen = try #require(try await local.database.visitors(since: .distantPast).first { $0.id == place })
    #expect(seen.visits == 1)
    #expect(seen.turnedAway == 1)
    #expect(seen.name == "Ada")
    #expect(seen.address == "192.0.2.10")
    #expect(seen.kind == .address)
  }

  @Test func activityOlderThanItsKeptForGoes() async throws {
    let local = try await LocalServer.start { $0.activityDays = 1 }
    defer { Task { await local.stop() } }
    let long = Date.now.addingTimeInterval(-2 * 86_400)
    local.database.activity.note(HotlineServerActivity(kind: .started, started: long, ended: long))
    local.database.activity.note(HotlineServerActivity(kind: .stopped))
    await local.server.writeActivity()
    await local.server.pruneActivity()
    let kept = try await local.database.activity(of: nil, limit: 100)
    #expect(!kept.contains { $0.started < .now.addingTimeInterval(-86_400) })
    #expect(kept.contains { $0.kind == .stopped })
  }

  @Test func howBusyItsBeenIsCountedByTheHour() async throws {
    let database = try HotlineServerDatabase(url: nil)
    let counter = database.statistics
    let now = Date.now
    let earlier = now.addingTimeInterval(-3 * 3_600)
    let longAgo = now.addingTimeInterval(-30 * 3_600)
    counter.count(\.visits, at: longAgo)
    counter.count(\.visits, at: earlier)
    counter.count(\.chatMessages, by: 3, at: earlier)
    counter.count(\.visits, at: now)
    counter.sent(1_000, at: now)
    counter.received(200, at: now)

    // Counted, and not yet written, it's counted all the same.
    let pastDay = now.addingTimeInterval(-86_400)
    #expect(try await database.statistics(since: pastDay) == HotlineServerStatistics(visits: 2, chatMessages: 3, bytesSent: 1_000, bytesReceived: 200))
    try await database.writeStatistics()
    #expect(try await database.statistics(since: pastDay) == HotlineServerStatistics(visits: 2, chatMessages: 3, bytesSent: 1_000, bytesReceived: 200))
    // Written again, an hour adds up.
    counter.count(\.chatMessages, at: earlier)
    try await database.writeStatistics()
    #expect(try await database.statistics(since: pastDay).chatMessages == 4)
    #expect(try await database.statistics(since: .distantPast).visits == 3)

    try await database.pruneStatistics(before: pastDay)
    #expect(try await database.statistics(since: .distantPast).visits == 2)
  }

  @Test func howBusyEachHoursBeenIsReadByTheHour() async throws {
    let database = try HotlineServerDatabase(url: nil)
    let counter = database.statistics
    let now = Date.now
    let thisHour = HotlineServerCounter.hour(of: now)
    let earlier = now.addingTimeInterval(-3 * 3_600)
    counter.count(\.visits, at: now.addingTimeInterval(-30 * 3_600))
    counter.count(\.visits, by: 2, at: earlier)
    try await database.writeStatistics()
    // Some written, and some still waiting, in an hour that's written and one that isn't.
    counter.count(\.visits, at: earlier)
    counter.count(\.downloads, at: now)

    let hours = try await database.hourlyStatistics(since: now.addingTimeInterval(-86_400))
    #expect(hours == [thisHour - 3: HotlineServerStatistics(visits: 3), thisHour: HotlineServerStatistics(downloads: 1)])
  }

  @Test func theChartHasTheLastDayByTheHour() {
    let now = Date(timeIntervalSince1970: 1_764_633_600 + 1_234)
    let thisHour = Date(timeIntervalSince1970: 1_764_633_600)
    let stats = HostActivityStats(period: .day, hours: [
      thisHour: HotlineServerStatistics(visits: 2),
      thisHour.addingTimeInterval(-5 * 3_600): HotlineServerStatistics(visits: 1, chatMessages: 4),
      // A day ago, so just before the first bar.
      thisHour.addingTimeInterval(-24 * 3_600): HotlineServerStatistics(visits: 9),
    ], now: now)
    #expect(stats.bars.count == 24)
    #expect(stats.bars.first?.start == thisHour.addingTimeInterval(-23 * 3_600))
    #expect(stats.bars.last?.start == thisHour)
    #expect(stats.bars[18].counts == HotlineServerStatistics(visits: 1, chatMessages: 4))
    #expect(stats.total == HotlineServerStatistics(visits: 3, chatMessages: 4))
  }

  @Test func theChartHasWeeksAndMonthsByTheDay() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    func time(_ month: Int, _ day: Int, _ hour: Int) throws -> Date {
      try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour)))
    }
    let now = try time(11, 30, 15).addingTimeInterval(20 * 60)
    let today = calendar.startOfDay(for: now)
    let hours = [
      try time(11, 29, 23): HotlineServerStatistics(downloads: 2),
      try time(11, 30, 9): HotlineServerStatistics(downloads: 1, uploads: 1),
      try time(11, 30, 10): HotlineServerStatistics(downloads: 3),
      // Before the month, whose first day's Nov 1, the day the clocks went back.
      try time(10, 31, 12): HotlineServerStatistics(downloads: 50),
    ]
    let week = HostActivityStats(period: .week, hours: hours, now: now, calendar: calendar)
    #expect(week.bars.count == 7)
    #expect(week.bars.last?.start == today)
    #expect(week.bars.last?.counts == HotlineServerStatistics(downloads: 4, uploads: 1))
    #expect(week.bars[5].counts.downloads == 2)
    #expect(week.total.downloads == 6)

    let month = HostActivityStats(period: .month, hours: hours, now: now, calendar: calendar)
    #expect(month.bars.count == 30)
    #expect(month.bars.first?.start == (try time(11, 1, 0)))
    #expect(month.total.downloads == 6)
  }

  @Test func theChartsLinesAreRoundWithRoomOverTheTallestBar() {
    #expect(HostActivityStats.scale(for: 0) == (top: 2, step: 1))
    #expect(HostActivityStats.scale(for: 1) == (top: 2, step: 1))
    #expect(HostActivityStats.scale(for: 3) == (top: 4, step: 2))
    #expect(HostActivityStats.scale(for: 7) == (top: 10, step: 5))
    #expect(HostActivityStats.scale(for: 10) == (top: 15, step: 5))
    #expect(HostActivityStats.scale(for: 23) == (top: 30, step: 10))
    #expect(HostActivityStats.scale(for: 37) == (top: 50, step: 25))
    #expect(HostActivityStats.scale(for: 140) == (top: 200, step: 100))
    #expect(HostActivityStats.scale(for: 1_234) == (top: 1_500, step: 500))
  }

  @Test func howFastItsSendingIsWorkedOutOverTheLastFewSeconds() {
    let counter = HotlineServerCounter()
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    for second in 0..<5 {
      counter.sent(10_000, at: start.addingTimeInterval(Double(second)))
    }
    counter.received(5_000, at: start.addingTimeInterval(4))
    // The second going on isn't whole yet, so it isn't counted.
    let rates = counter.rates(at: start.addingTimeInterval(5))
    #expect(rates.sending == 10_000)
    #expect(rates.receiving == 1_000)
    #expect(counter.rates(at: start.addingTimeInterval(60)) == (0, 0))
  }

  @Test func aRealServerCountsWhatHappens() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "192.0.2.1"
    let ada = try await local.connect(name: "Ada")
    addresses.current = "192.0.2.2"
    let bea = try await local.connect(name: "Bea")
    defer { Task { await ada.disconnect(); await bea.disconnect() } }
    let beaID = try await local.userID(of: "Bea")
    try await ada.client.sendChat("hello")
    try await ada.client.sendChat("anyone?")
    try await ada.client.sendInstantMessage("hi", to: beaID)
    _ = await bea.events.first { if case .chatMessage(let text) = $0, text.contains("anyone?") { text } else { nil } }

    let live = await local.server.liveStatistics()
    #expect(live.people == 2)
    await local.server.writeActivity()
    let stats = try await local.database.statistics(since: .now.addingTimeInterval(-3_600))
    #expect(stats.visits == 2)
    #expect(stats.chatMessages == 2)
    #expect(stats.privateMessages == 1)
    #expect(stats.bytesSent > 0)
    #expect(stats.bytesReceived > 0)
  }

  @Test func statisticsFromElsewhereAreKeptToWhatCanBeCounted() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Statistics-\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    do {
      let database = try HotlineServerDatabase(url: url)
      database.statistics.count(\.visits, by: 5)
      try await database.writeStatistics()
      await database.close()
    }
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path(percentEncoded: false), &db) == SQLITE_OK)
    sqlite3_exec(db, "INSERT INTO statistics (hour, visits, bytes_sent) VALUES (1, -7, -9); INSERT INTO statistics (hour, visits) VALUES (99999999999, 1)", nil, nil, nil)
    sqlite3_close(db)

    let contents = try HotlineServerDatabase.readUntrusted(url)
    #expect(contents.statistics.count == 2)
    #expect(contents.statistics[1] == HotlineServerStatistics())
    let fresh = try HotlineServerDatabase(url: nil)
    try await fresh.insert(contents)
    #expect(try await fresh.statistics(since: .distantPast).visits == 5)
  }

  @Test func theMenuBarShowsNumbersShort() {
    #expect(HostMenuBarPanel.count(950) == "950")
    #expect(HostMenuBarPanel.count(1_200) == "1.2K")
    #expect(HostMenuBarPanel.speed(0) == "0 KB/s")
    #expect(HostMenuBarPanel.speed(512) == "0.5 KB/s")
    #expect(HostMenuBarPanel.speed(12_345) == "12 KB/s")
    #expect(HostMenuBarPanel.speed(1_500_000) == "1.5 MB/s")
    let stats = HostMenuBarPanel.pastDay(HotlineServerStatistics(visits: 1, chatMessages: 340, downloads: 8, uploads: 2))
    #expect(stats.map(\.label) == ["Visit", "Chat", "Downloads", "Uploads"])
    #expect(stats.map(\.value) == ["1", "340", "8", "2"])
  }

  @Test func whatTheHostSendsEveryoneIsKept() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    await local.server.broadcast("Back in five")
    #expect(await ada.events.first { if case .serverMessage(let text) = $0, text == "Back in five" { text } else { nil } } != nil)
    let sent = try #require(await written(local, of: HotlineServerVisitor.host) { $0.kind == .broadcast })
    #expect(sent.detail == "Back in five")
    #expect(HostActivityText.line(for: sent, shownFor: nil).subtitle == "Sent to everyone by you")
  }

  @Test func whatsNotedIsWrittenInAMomentThoughNoOnesOn() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    // With no one on, housekeeping rests half a minute at a time, until something's noted.
    try await Task.sleep(for: .seconds(2))
    let noted = ContinuousClock.now
    await local.server.broadcast("Anyone there?")
    let written = await eventually(within: .seconds(5)) {
      (try? await local.database.activity(of: nil, limit: 20))?.contains { $0.kind == .broadcast } == true ? true : nil
    }
    #expect(written == true)
    #expect(ContinuousClock.now - noted < .seconds(4))
    // Nothing's left waiting.
    #expect(!local.server.activity.hasWaiting)
  }

  // MARK: - The Log

  @Test func runsAreCountedUntilTheyStopForAWhile() throws {
    let log = HotlineServerActivityLog(after: 0)
    let start = Date.now
    let visitor = HotlineServerVisitor.address("203.0.113.1")
    for second in 0..<3 {
      log.count(.turnedAway, visitor: visitor, key: "tooOften", lull: .seconds(60), at: start.addingTimeInterval(Double(second)))
    }
    // Another reason is another run.
    log.count(.turnedAway, visitor: visitor, key: "banned", lull: .seconds(60), at: start)
    var written = log.take(now: start.addingTimeInterval(3))
    #expect(written.map(\.count) == [3, 1])
    #expect(written.first?.ended == start.addingTimeInterval(2))

    // After a lull, a new one.
    log.count(.turnedAway, visitor: visitor, key: "tooOften", lull: .seconds(60), at: start.addingTimeInterval(120))
    written = log.take(now: start.addingTimeInterval(120))
    #expect(written.map(\.count) == [1])
    #expect(written.first?.id == 3)
  }

  @Test func aFloodFromEverywhereIsCountedAsFromManyPlaces() throws {
    let log = HotlineServerActivityLog(after: 0)
    for index in 0..<(HotlineServerActivityLog.maxRuns + 10) {
      log.turnedAway("10.\(index / 65_536 % 256).\(index / 256 % 256).\(index % 256)", because: .tooOften)
    }
    // Other kinds still have their own room.
    log.count(.privateMessages, visitor: HotlineServerVisitor.address("192.0.2.1"), lull: .seconds(60))
    let written = log.take()
    #expect(written.count == HotlineServerActivityLog.maxRuns + 2)
    let many = try #require(written.first { $0.detail == HotlineServerActivityLog.manyPlaces })
    #expect(many.count == 10)
    #expect(many.visitor == nil)
    #expect(written.contains { $0.kind == .privateMessages })
  }

  @Test func activityFromElsewhereIsTidied() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Activity-\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    do {
      let database = try HotlineServerDatabase(url: url)
      database.activity.note(HotlineServerActivity(kind: .visit, visitor: HotlineServerVisitor.account("ada"), name: "Ada"))
      try await database.writeActivity()
      await database.close()
    }
    // Changed by hand: a visitor no server makes, a count out of range, and a kind there isn't.
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path(percentEncoded: false), &db) == SQLITE_OK)
    sqlite3_exec(db, """
      INSERT INTO activity (id, kind, visitor, started, count, actor) VALUES (2, 'visit', 'evil:x', 1700000000, -5, 'host');
      INSERT INTO activity (id, kind, visitor, started, count) VALUES (3, 'somethingNew', 'host', 1700000000, 1);
      INSERT INTO activity (id, kind, visitor, started, count) VALUES (4, 'chat', 'host', 1e300, 1);
      """, nil, nil, nil)
    sqlite3_close(db)

    let contents = try HotlineServerDatabase.readUntrusted(url)
    #expect(contents.activity.map(\.id) == [1, 2])
    let odd = try #require(contents.activity.last)
    #expect(odd.visitor == nil)
    #expect(odd.count == 1)
    #expect(odd.actor == HotlineServerVisitor.host)

    // Put in a new database, what's noted next comes after it.
    let fresh = try HotlineServerDatabase(url: nil)
    try await fresh.insert(contents)
    #expect(try #require(fresh.activity.note(HotlineServerActivity(kind: .started))) == 3)
  }

  // MARK: - How It Reads

  @Test func bansForAWhileSayForHowLong() {
    var ban = HotlineServerActivity(id: 1, kind: .bannedForAWhile, name: "Spammers", address: "203.0.113.0/24", detail: "86400", actor: HotlineServerVisitor.host)
    #expect(HostActivityText.line(for: ban, shownFor: nil).title == "You banned Spammers for 1 day")
    ban.detail = "3600"
    #expect(HostActivityText.line(for: ban, shownFor: nil).title == "You banned Spammers for 1 hour")
  }

  @Test func activityReadsForWhoItsShownFor() {
    let ada = HotlineServerVisitor.address("203.0.113.20")
    let ban = HotlineServerActivity(id: 1, kind: .bannedForGood, visitor: ada, name: "Ada", address: "203.0.113.20", actor: HotlineServerVisitor.host, actorName: "Dustin")
    #expect(HostActivityText.line(for: ban, shownFor: nil).title == "Dustin banned Ada for good")
    #expect(HostActivityText.line(for: ban, shownFor: ada).title == "Banned for good, by Dustin")
    #expect(HostActivityText.line(for: ban, shownFor: HotlineServerVisitor.host).title == "Banned Ada for good")
    var byYou = ban
    byYou.actorName = nil
    #expect(HostActivityText.line(for: byYou, shownFor: nil).title == "You banned Ada for good")

    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let visit = HotlineServerActivity(id: 2, kind: .visit, visitor: ada, started: start, ended: start.addingTimeInterval(7_300), name: "B", clientVersion: 190, isSecure: true)
    let line = HostActivityText.line(for: visit, shownFor: ada)
    #expect(line.title == "Connected for 2 hours")
    #expect(line.subtitle == "As “B”, Hotline 1.9, secure")

    let flood = HotlineServerActivity(id: 3, kind: .turnedAway, visitor: ada, started: start, ended: start.addingTimeInterval(120), address: "203.0.113.20", detail: "tooOften", count: 120)
    #expect(HostActivityText.line(for: flood, shownFor: nil).title == "203.0.113.20 was turned away 120 times")
    #expect(HostActivityText.line(for: flood, shownFor: ada).subtitle == "Connecting too often · In 2 minutes")

    let messages = HotlineServerActivity(id: 4, kind: .privateMessages, visitor: ada, started: start, ended: start.addingTimeInterval(30), name: "Ada", count: 40)
    #expect(HostActivityText.line(for: messages, shownFor: ada).title == "Sent 40 private messages")
    #expect(HostActivityText.line(for: messages, shownFor: ada).subtitle == "In under a minute")

    // Kept out for flooding, by the server itself, and only disconnected on this Mac.
    let flooded = HotlineServerActivity(id: 5, kind: .bannedForNow, visitor: ada, name: "Ada", address: "203.0.113.20", detail: "flooding")
    #expect(HostActivityText.line(for: flooded, shownFor: nil).title == "Ada was disconnected and kept out for 30 minutes")
    #expect(HostActivityText.line(for: flooded, shownFor: ada).title == "Disconnected and kept out for 30 minutes")
    #expect(HostActivityText.line(for: flooded, shownFor: ada).subtitle == "As they kept sending too much, too fast")
    var here = flooded
    here.kind = .disconnected
    #expect(HostActivityText.line(for: here, shownFor: nil).title == "Ada was disconnected")
    #expect(HostActivityText.line(for: here, shownFor: nil).subtitle == "As they kept sending too much, too fast")

    let seen = HotlineServerVisitor(id: ada, name: "Bea", otherNames: ["Bee", "B"], address: "192.168.1.31", lastSeen: .now, visits: 3)
    #expect(HostActivityText.summary(of: seen) == "Guest · also “Bee” and “B”")
    #expect(HostActivityText.details(of: seen, isOn: true) == "Guest · 192.168.1.31 · 3 visits · on now")
  }
}

/// The first entry `match` picks out of what `local`'s server has written of `visitor`'s activity,
/// or everyone's, having it write what's waiting first, waiting up to five seconds for one.
private func written(_ local: LocalServer, of visitor: HotlineServerVisitor.ID?, _ match: @escaping @Sendable (HotlineServerActivity) -> Bool) async -> HotlineServerActivity? {
  await eventually {
    await local.server.writeActivity()
    return try? await local.database.activity(of: visitor, limit: 1_000).first(where: match)
  }
}
