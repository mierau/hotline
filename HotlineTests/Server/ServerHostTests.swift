import Foundation
import ImageIO
import Network
import NetSocket
import Testing
import SystemConfiguration
import UniformTypeIdentifiers
@testable import Hotline

/// The server as the app hosts it: started and stopped from Settings, saving what's set, managing
/// accounts through the account screens, and moved from Mac to Mac.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerHostTests {
  @Test func itStartsStopsAndShowsWhosOn() async throws {
    try await withHost { host in
      await host.start()
      #expect(host.state == .running)
      #expect(host.problem == nil)
      #expect(host.certificate != nil)

      let client = try await self.connect(to: host, name: "Ada")
      #expect(await eventually { @MainActor in host.people.map(\.name) == ["Ada"] ? true : nil } == true)

      await host.stop()
      #expect(host.state == .stopped)
      #expect(host.people.isEmpty)
      #expect(await client.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } == "The server is shutting down.")
    }
  }

  @Test func turningOffTellsEveryoneWhatYouWrite() async throws {
    try await withHost { host in
      await host.start()
      let ada = try await self.connect(to: host, name: "Ada")
      #expect(await eventually { @MainActor in host.people.isEmpty ? nil : true } == true)
      await host.stop(message: "Back after the update!")
      #expect(host.state == .stopped)
      #expect(await ada.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } == "Back after the update!")

      // Quitting tells them too, and leaves it to start again as Hotline next opens.
      await host.start()
      let grace = try await self.connect(to: host, name: "Grace")
      #expect(await eventually { @MainActor in host.people.isEmpty ? nil : true } == true)
      await host.stopForQuitting(message: "Quitting for now.")
      #expect(await grace.events.first { if case .disconnectMessage(let text) = $0 { text } else { nil } } == "Quitting for now.")
      #expect(host.state == .running)
    }
  }

  @Test func howItListensOnlyChangesWhileItsStopped() async throws {
    try await withHost { host in
      let port = host.configuration.port
      #expect(host.canChangeListening)
      await host.start()
      #expect(!host.canChangeListening)
      host.update {
        $0.port = port + 10
        $0.encryption.isRequired = true
        $0.name = "Still Changes"
      }
      // What can change while it runs does, and how it listens waits.
      #expect(host.configuration.port == port)
      #expect(host.configuration.encryption.isRequired == false)
      #expect(host.configuration.name == "Still Changes")
      #expect(host.status.port == port)

      await host.stop()
      host.update { $0.port = port + 10 }
      #expect(host.configuration.port == port + 10)
    }
  }

  @Test func whatsSetIsSavedAndReadBack() async throws {
    try await withHost { host in
      host.update {
        $0.name = "The Rusty Modem"
        $0.trackers = [.init(host: "hltracker.com")]
      }
      let again = ServerHost(folder: host.folder, keychainLabel: "unused", affectsThisMac: false)
      #expect(again.configuration.name == "The Rusty Modem")
      #expect(again.configuration.trackers.map(\.host) == ["hltracker.com"])
    }
  }

  @Test func everyoneStaysChosenBeforeAnyTrackersAreAdded() async throws {
    try await withHost { host in
      host.update { $0.hostReach = .everyone }
      #expect(host.configuration.hostReach == .everyone)
      #expect(host.configuration.trackers.isEmpty)
      // Listed on the first tracker added, and on none once it's taken away, still for everyone.
      host.update { $0.trackers = [.init(host: "tracker.example.com")] }
      #expect(host.configuration.listsOnTrackers)
      host.update { $0.trackers = [] }
      #expect(host.configuration.hostReach == .everyone)
      host.update { $0.hostReach = .community }
      #expect(!host.configuration.listsOnTrackers)
    }
  }

  @Test func trackersSayWhetherTheyreOnlineAndListYourServer() async throws {
    try await withHost { host in
      let port = host.configuration.port
      let asked = TrackerAsks()
      let listing = try await Self.listingTracker([("Elsewhere", 5500), ("Rusty", port)], counting: asked)
      defer { Task { await listing.stop() } }
      let closed = try await NetSocket.listen(interface: .loopback)
      let closedPort = closed.port
      await closed.stop()
      host.update {
        $0.name = "Rusty"
        $0.hostReach = .everyone
        $0.trackers = [.init(host: "127.0.0.1", port: listing.port + 1), .init(host: "127.0.0.1", port: closedPort + 1)]
      }
      let online = host.configuration.trackers[0].id
      let gone = host.configuration.trackers[1].id

      // Off, each says whether it's online, and how many it lists.
      await host.checkTrackers()
      #expect(host.trackerChecks[online] == .online(servers: 2, listsYours: nil))
      #expect(host.trackerChecks[gone] == .offline("Isn't taking connections"))

      // Listed as it runs, yours is found by its name and port, and not by another name.
      await host.start()
      await host.checkTrackers()
      #expect(host.trackerChecks[online] == .online(servers: 2, listsYours: true))
      host.update { $0.name = "Someone Else" }
      await host.checkTrackers()
      #expect(host.trackerChecks[online] == .online(servers: 2, listsYours: false))

      // Asked a moment ago, they aren't asked again as Audience opens.
      let before = await asked.count
      await host.checkTrackers(ifOlderThan: .seconds(60))
      #expect(await asked.count == before)
      await host.stop()
    }
  }

  @Test func trackerAddressesAreReadAsTheyreTyped() {
    typealias Tracker = HotlineServerConfiguration.Tracker
    func parsed(_ typed: String) -> String? {
      Tracker.parse(typed).map { "\($0.host) \($0.port)" }
    }
    #expect(parsed("tracker.example.com") == "tracker.example.com 5499")
    #expect(parsed("  tracker.example.com:5500 ") == "tracker.example.com 5500")
    #expect(parsed("10.0.0.1:5499") == "10.0.0.1 5499")
    #expect(parsed("[2001:db8::1]:5500") == "2001:db8::1 5500")
    #expect(parsed("[2001:db8::1]") == "2001:db8::1 5499")
    #expect(parsed("2001:db8::1") == "2001:db8::1 5499")
    for typed in ["", ":5499", "tracker.example.com:", "tracker.example.com:port", "tracker.example.com:70000", "tracker.example.com:0", "tracker example.com", "hotline://tracker.example.com", "[2001:db8::1", "[2001:db8::1]5500", "a:b:c", "..."] {
      #expect(parsed(typed) == nil, "\(typed)")
    }
    // The popular ones offered under + are each an address, once.
    let popular = Hotline.Tracker.popular
    #expect(popular.allSatisfy { parsed($0) == "\($0) 5499" })
    #expect(Set(popular).count == popular.count)
    // Shown as it's typed, with its port when it isn't the usual one.
    #expect(Tracker(host: "tracker.example.com").address == "tracker.example.com")
    #expect(Tracker(host: "tracker.example.com", port: 5500).address == "tracker.example.com:5500")
    #expect(Tracker(host: "2001:db8::1", port: 5500).address == "[2001:db8::1]:5500")
  }

  @Test func aTrackerIsKeptOnceItAnswersAndChangedTheSameWay() async throws {
    try await withHost { host in
      let asked = TrackerAsks()
      let listing = try await Self.listingTracker([("Elsewhere", 5500)], counting: asked)
      defer { Task { await listing.stop() } }
      let other = try await Self.listingTracker([("Elsewhere", 5500), ("Another", 5501)], counting: asked)
      defer { Task { await other.stop() } }
      let closed = try await NetSocket.listen(interface: .loopback)
      let closedPort = closed.port
      await closed.stop()
      let drafts = HostTrackerDrafts()

      // Typed in a row, it's checked, and kept once it answers, with how it answered.
      let first = drafts.start()
      drafts.type("127.0.0.1:\(listing.port + 1)", in: first)
      let id = try #require(await drafts.commit(first, host: host))
      #expect(host.configuration.trackers.map(\.address) == ["127.0.0.1:\(listing.port + 1)"])
      #expect(host.trackerChecks[id] == .online(servers: 1, listsYours: nil))
      #expect(drafts.drafts.isEmpty)

      // One that doesn't answer, isn't an address, or is there already isn't kept, and says why.
      let second = drafts.start()
      drafts.type("127.0.0.1:\(closedPort + 1)", in: second)
      #expect(await drafts.commit(second, host: host) == nil)
      #expect(drafts.drafts.first?.problem == "Isn't taking connections")
      drafts.type("127.0.0.1:port", in: second)
      #expect(await drafts.commit(second, host: host) == nil)
      #expect(drafts.drafts.first?.problem == "That isn't a valid address.")
      drafts.type("127.0.0.1:\(listing.port + 1)", in: second)
      #expect(await drafts.commit(second, host: host) == nil)
      #expect(drafts.drafts.first?.problem == "It's already in the list.")
      // Left without a change, it isn't tried again, and with nothing in it, it's gone.
      #expect(await drafts.commit(second, host: host, again: false) == nil)
      #expect(drafts.drafts.first?.problem == "It's already in the list.")
      drafts.type("", in: second)
      #expect(await drafts.commit(second, host: host) == nil)
      #expect(drafts.drafts.isEmpty)
      #expect(host.configuration.trackers.count == 1)

      // Changed, it's checked the same way, keeping its password, and left as it was, it just goes.
      host.setTrackerPassword("secret", for: id)
      let tracker = try #require(host.configuration.trackers.first)
      let unchanged = drafts.change(tracker)
      #expect(drafts.drafts.first?.address == "127.0.0.1:\(listing.port + 1)")
      #expect(await drafts.commit(unchanged, host: host) == id)
      #expect(drafts.drafts.isEmpty)
      let changed = drafts.change(tracker)
      drafts.type("127.0.0.1:\(other.port + 1)", in: changed)
      #expect(await drafts.commit(changed, host: host) == id)
      #expect(host.configuration.trackers.map(\.address) == ["127.0.0.1:\(other.port + 1)"])
      #expect(host.configuration.trackers.first?.password == "secret")
      #expect(host.trackerChecks[id] == .online(servers: 2, listsYours: nil))

      // Taken off, and no more than there can be.
      host.removeTracker(id)
      #expect(host.configuration.trackers.isEmpty)
      #expect(host.trackerChecks[id] == nil)
      host.update { $0.trackers = (0..<HotlineServerConfiguration.maxTrackers).map { .init(host: "tracker\($0).example.com") } }
      let more = drafts.start()
      drafts.type("127.0.0.1:\(listing.port + 1)", in: more)
      #expect(await drafts.commit(more, host: host) == nil)
      #expect(drafts.drafts.first?.problem == "Your server can be listed on up to 32 trackers.")
    }
  }

  @Test func aLinkToYourServerIsKnownWhateverItWasLinkedBy() async throws {
    try await withHost { host in
      await host.start()
      let port = Int(try #require(host.status.port))
      let tls = Int(try #require(host.status.encryptedPort))
      let connected = Server(name: nil, description: nil, address: "127.0.0.1", port: port)
      @MainActor func isSame(_ string: String, as server: Server = connected, securePort: Int? = nil) throws -> Bool {
        let url = try #require(URL(string: string))
        let link = try #require(Server(url: url))
        return link.isSameServer(as: server, securePort: securePort, host: host)
      }
      // Linked by someone connected to it another way, it's still this server, on its ports.
      #expect(try isSame("hotline://localhost:\(port)/files/Shot.png"))
      #expect(try isSame("hotlines://localhost:\(tls)/files/Shot.png"))
      #expect(try !isSame("hotline://localhost:\(port + 9)/files/Shot.png"))
      #expect(try !isSame("hotline://hotline.example.com:\(port)/files/Shot.png"))
      // Connected to it securely, too.
      let secure = Server(name: nil, description: nil, address: "localhost", port: port, tlsPort: tls)
      #expect(try isSame("hotline://127.0.0.1:\(port)/files/Shot.png", as: secure, securePort: tls))

      // Another server's links are by its address and port, as they always were, a secure one's by
      // the TLS port.
      let elsewhere = Server(name: nil, description: nil, address: "hotline.example.com")
      #expect(try isSame("hotline://HOTLINE.example.com/files/Shot.png", as: elsewhere))
      #expect(try isSame("hotlines://hotline.example.com/files/Shot.png", as: elsewhere, securePort: 5600))
      #expect(try !isSame("hotlines://hotline.example.com:5601/files/Shot.png", as: elsewhere, securePort: 5600))
      #expect(try !isSame("hotline://hotline.example.com:5502/files/Shot.png", as: elsewhere))
      await host.stop()
      // Once it's off, it's nothing but its address.
      #expect(try !isSame("hotline://localhost:\(port)/files/Shot.png"))
    }
  }

  /// A tracker on this Mac that answers each request for its list with `servers`, as trackers do
  /// over TCP, counting how many times it's asked.
  static func listingTracker(_ servers: [(name: String, port: UInt16)], counting asked: TrackerAsks) async throws -> NetSocket.Listener {
    let listener = try await NetSocket.listen(interface: .loopback)
    var records = Data()
    for server in servers {
      records.append(contentsOf: [127, 0, 0, 1, UInt8(server.port >> 8), UInt8(server.port & 0xFF), 0, 0, 0, 0])
      let name = Array(server.name.utf8)
      records.append(UInt8(name.count))
      records.append(contentsOf: name)
      records.append(0)
    }
    let count = UInt16(servers.count)
    let length = UInt16(records.count + 4)
    var reply = Data("HTRK".utf8) + Data([0, 1])
    reply.append(contentsOf: [0, 1, UInt8(length >> 8), UInt8(length & 0xFF), UInt8(count >> 8), UInt8(count & 0xFF), UInt8(count >> 8), UInt8(count & 0xFF)])
    reply.append(records)
    let answer = reply
    Task {
      for await socket in listener {
        await asked.add()
        Task {
          _ = try? await socket.read(6)
          _ = try? await socket.write(answer)
          await socket.close()
        }
      }
    }
    return listener
  }

  @Test func aPortInUseIsExplained() async throws {
    let blocker = try await NetSocket.listen(interface: .loopback)
    defer { Task { await blocker.stop() } }
    try await withHost(port: blocker.port) { host in
      await host.start()
      #expect(host.state == .stopped)
      #expect(host.problem?.text == "Port \(blocker.port) is being used by another app. Quit it, or choose other ports for your server.")
      // Put right by choosing other ports.
      #expect(host.problem?.fix == .ports)
    }
  }

  @Test func guestsAreLetInOrKeptOutFromTheAccountScreens() async throws {
    try await withHost { host in
      await host.start()
      let switching: any GuestSwitching = host
      switching.allowsGuests = false
      #expect(host.configuration.allowsGuests == false)
      #expect(await eventually { await host.server?.configuration.allowsGuests == false ? true : nil } == true)
      await #expect(throws: HotlineClientError.self) {
        _ = try await self.connect(to: host, name: "Visitor")
      }

      switching.allowsGuests = true
      #expect(await eventually { await host.server?.configuration.allowsGuests == true ? true : nil } == true)
      let visitor = try await self.connect(to: host, name: "Visitor")
      await visitor.disconnect()
      // Guests' account stays either way, as it says what they can do.
      #expect(try await host.getAccounts().contains { $0.login == "guest" })
    }
  }

  @Test func accountsAreManagedThroughTheAccountScreens() async throws {
    try await withHost { host in
      let manager: any AccountManaging = host
      try await manager.createUser(name: "Bea", login: "bea", password: "hunter2", access: HotlineUserAccessOptions.guest.rawValue)
      let listed = try await manager.getAccounts()
      // With the accounts every server starts with, made with its database.
      #expect(Set(listed.map(\.login)) == ["admin", "bea", "guest"])
      #expect(listed.first { $0.login == "bea" }?.persisted == true)

      await host.start()
      // Renamed, keeping the password, as the account screen does with an unchanged one.
      try await manager.setUser(name: "Beatrice", login: "bea", newLogin: "bee", password: nil, access: HotlineUserAccessOptions.guest.rawValue)
      let client = try await self.connect(to: host, name: "Bee", login: "bee", password: "hunter2")
      await client.disconnect()

      try await manager.deleteUser(login: "bee")
      #expect(try await manager.getAccounts().contains { $0.login == "bee" } == false)
    }
  }

  @Test func connectingAsAdminFromThisMacNeedsNoPassword() async throws {
    try await withHost { host in
      await host.start()
      let server = try #require(await host.adminServer())
      #expect(server.address == "127.0.0.1")
      #expect(server.login == HotlineServer.adminLogin)
      let client = try await self.connect(to: host, name: "Host", login: server.login, password: server.password)
      let access = await client.events.first { event -> HotlineUserAccessOptions? in
        if case .userAccess(let access) = event { access } else { nil }
      }
      #expect(access == .admin)
      await client.disconnect()
    }
  }

  @Test func bannersAreMadeKeptAndRemoved() async throws {
    try await withHost { host in
      let picture = FileManager.default.temporaryDirectory.appending(component: "Banner-\(UUID()).png")
      try HostedBannerTests.picture(width: 900, height: 300, encodedAs: .png).write(to: picture)
      defer { try? FileManager.default.removeItem(at: picture) }

      #expect(!host.configuration.showsBanner)
      await host.addBanners(from: [picture])
      let banner = try #require(host.configuration.banners.first)
      #expect(banner.kind == .jpeg)
      #expect(FileManager.default.fileExists(atPath: host.bannerURL(banner).path(percentEncoded: false)))
      // The first turns it on, and the last going turns it off.
      #expect(host.configuration.showsBanner)

      host.removeBanner(banner)
      #expect(host.configuration.banners.isEmpty)
      #expect(!host.configuration.showsBanner)
      #expect(!FileManager.default.fileExists(atPath: host.bannerURL(banner).path(percentEncoded: false)))

      // Something that isn't a picture is said to be, by name, for whoever chose it to be told
      // at once, and leaves nothing behind.
      let notes = FileManager.default.temporaryDirectory.appending(component: "Notes-\(UUID()).txt")
      try Data("Not a picture".utf8).write(to: notes)
      defer { try? FileManager.default.removeItem(at: notes) }
      #expect(await host.addBanners(from: [notes]) == [notes.lastPathComponent])
      #expect(host.problem == nil)
      #expect(host.configuration.banners.isEmpty)

      // An SVG, which ImageIO can't read, is drawn as a picture first, and kept as it was.
      let svg = FileManager.default.temporaryDirectory.appending(component: "Banner-\(UUID()).svg")
      try Data(##"<svg xmlns="http://www.w3.org/2000/svg" width="234" height="30"><rect width="234" height="30" fill="#3478f6"/></svg>"##.utf8).write(to: svg)
      defer { try? FileManager.default.removeItem(at: svg) }
      #expect(await host.addBanners(from: [svg]).isEmpty)
      let drawn = try #require(host.configuration.banners.first)
      #expect(drawn.kind == .jpeg)
      let made = try #require(CGImageSourceCreateWithURL(host.bannerURL(drawn) as CFURL, nil))
      let properties = try #require(CGImageSourceCopyPropertiesAtIndex(made, 0, nil) as? [CFString: Any])
      #expect(properties[kCGImagePropertyPixelWidth] as? Int == Int(HotlineServerBanners.size.width))
      #expect(properties[kCGImagePropertyPixelHeight] as? Int == Int(HotlineServerBanners.size.height))
      let originals = try FileManager.default.contentsOfDirectory(atPath: host.folder.bannersURL.path(percentEncoded: false))
      #expect(originals.contains("\(drawn.id.uuidString) Original.svg"))
    }
  }

  @Test func aServerMovesWholeInOneFile() async throws {
    try await withHost { host in
      host.update { $0.name = "Moving Day" }
      try await (host as any AccountManaging).createUser(name: "Bea", login: "bea", password: "hunter2", access: HotlineUserAccessOptions.guest.rawValue)
      await host.start()
      await host.stop()
      let key = try Data(contentsOf: host.folder.identityURL.appending(component: "Key.pem"))

      let archive = FileManager.default.temporaryDirectory.appending(component: "Moving-\(UUID()).hotlineserver")
      defer { try? FileManager.default.removeItem(at: archive) }
      try await host.export(to: archive, password: "correct horse")

      try await withHost { other in
        await #expect(throws: HotlineServerArchive.Failure.wrongPassword) {
          try await other.importServer(from: archive, password: "wrong")
        }
        try await other.importServer(from: archive, password: "correct horse")
        #expect(other.configuration.name == "Moving Day")
        #expect(try Data(contentsOf: other.folder.identityURL.appending(component: "Key.pem")) == key)
        let account = try await HotlineServerDatabase(url: other.folder.databaseURL).account(login: "bea")
        #expect(account?.password?.matches("hunter2") == true)
      }
    }
  }

  @Test func archivesNeverWriteOutsideTheServersFolder() throws {
    #expect(HotlineServerArchive.isServerFile("Server.json"))
    #expect(HotlineServerArchive.isServerFile("Banners/Logo.jpg"))
    for path in ["../Evil", "Banners/../../Evil", "/etc/passwd", "Banners/Deeper/File", "Identity/..", "Other/File"] {
      #expect(!HotlineServerArchive.isServerFile(path), "\(path)")
    }
    let sealed = try HotlineServerArchive.seal([("Banners/../../Evil", Data("x".utf8))], password: "pw")
    #expect(throws: HotlineServerArchive.Failure.unexpectedFile("Banners/../../Evil")) {
      _ = try HotlineServerArchive.open(sealed, password: "pw")
    }
  }

  @Test func activityIsKeptAsLongAsItsSetToBeWhileItsOff() async throws {
    try await withHost { host in
      let database = try await host.prepare().database
      let long = Date.now.addingTimeInterval(-10 * 86_400)
      database.activity.note(HotlineServerActivity(kind: .started, started: long, ended: long))
      database.activity.note(HotlineServerActivity(kind: .stopped))
      try await database.writeActivity()
      #expect(try await host.activity(of: nil).count == 2)

      // Off, and kept for a week from now on: what's older goes, and what shows it looks again.
      let version = host.activityVersion
      host.update { $0.activityDays = 7 }
      #expect(await eventually { @MainActor in host.activityVersion > version ? true : nil } == true)
      #expect(try await host.activity(of: nil).map(\.kind) == [.stopped])
    }
  }

  @Test func someoneWhosLeftCanBeBannedAndLetBackInWhileItsOff() async throws {
    try await withHost { host in
      let visitor = HotlineServerVisitor(id: HotlineServerVisitor.address("203.0.113.5"), name: "Ada", address: "203.0.113.5", lastSeen: .now, visits: 1)
      #expect(visitor.canBeBanned)
      await host.ban(visitor, for: nil)
      #expect(host.isBanned(visitor))
      // Saved, so it's known as banned the next time Hotline opens.
      let again = ServerHost(folder: host.folder, keychainLabel: "unused", affectsThisMac: false)
      _ = try await again.prepare()
      #expect(again.isBanned(visitor))
      await again.closeForTesting()

      await host.liftBan(visitor)
      #expect(!host.isBanned(visitor))
      let kinds = try await host.activity(of: visitor.id).map(\.kind)
      #expect(kinds == [.unbanned, .bannedForGood])
      // This Mac never can be.
      #expect(!HotlineServerVisitor(id: HotlineServerVisitor.host, address: "127.0.0.1", lastSeen: .now).canBeBanned)
    }
  }

  @Test func howItFitsInOnThisMacIsLeftAloneByTests() async throws {
    try await withHost { host in
      let keys = ["server in menu bar", "server keeps mac awake", "server running", "server has started"]
      let before = keys.map { UserDefaults.standard.object(forKey: $0).map { "\($0)" } }
      host.showMenuBarItem(true)
      host.keepMacAwake(true)
      #expect(host.showsMenuBarItem && host.keepsMacAwake)
      // Never on before, it's welcomed, with the name a test's own server keeps.
      #expect(!host.hasStarted)
      #expect(host.configuration.name == HotlineServerConfiguration().name)
      await host.start()
      #expect(host.hasStarted)
      #expect(host.startedAt != nil)
      #expect(host.statusText == "Online")
      #expect(host.link?.hasPrefix("hotlines://") == true)
      await host.stop()
      #expect(host.startedAt == nil)
      #expect(host.link == nil)
      #expect(host.hasStarted)
      // This Mac's own preferences are only the app's to change.
      #expect(keys.map { UserDefaults.standard.object(forKey: $0).map { "\($0)" } } == before)
    }
  }

  // MARK: - In the Servers List

  @Test func yourServerIsAtTheTopOfTheServersListWhileItsOn() async throws {
    try await withHost { host in
      host.update {
        $0.name = "The Rusty Modem"
        $0.description = "Dial-up nostalgia"
      }
      #expect(!HostServerRow.isShown(for: host, searching: ""))
      await host.start()
      #expect(HostServerRow.isShown(for: host, searching: ""))
      // Searched for as a tracker's servers are, by every word of its name and description
      #expect(HostServerRow.isShown(for: host, searching: "rusty MODEM"))
      #expect(HostServerRow.isShown(for: host, searching: "modem nostalgia"))
      #expect(!HostServerRow.isShown(for: host, searching: "rusty phone"))
      await host.stop()
      #expect(!HostServerRow.isShown(for: host, searching: ""))
    }
  }

  @Test func yourServerIsKnownWhenBonjourFindsIt() async throws {
    try await withHost { host in
      let port = host.configuration.port
      #expect(!host.isThisServer(address: "127.0.0.1", port: port))
      await host.start()
      #expect(host.isThisServer(address: "127.0.0.1", port: port))
      #expect(host.isThisServer(address: "localhost.", port: port))
      // This Mac by its name on the network, as Bonjour resolves it, with its last dot
      let name = try #require(SCDynamicStoreCopyLocalHostName(nil) as String?)
      #expect(host.isThisServer(address: "\(name.uppercased()).local.", port: port))
      // Another port here, or the same port elsewhere, is another server.
      #expect(!host.isThisServer(address: "127.0.0.1", port: port + 1))
      #expect(!host.isThisServer(address: "elsewhere.local", port: port))
      #expect(!host.isThisServer(address: nil, port: port))
    }
  }

  @Test func youCanConnectAsAGuestBesideTheAdmin() async throws {
    try await withHost { host in
      #expect(host.guestServer() == nil)
      await host.start()
      let guest = try #require(host.guestServer())
      let admin = try #require(await host.adminServer())
      #expect(guest.login.isEmpty)
      #expect(guest.port == Int(host.configuration.port))
      // Windows are one to a server, so the guest's is its own.
      #expect(guest != admin)

      let client = try await HotlineClient.connect(
        host: guest.address, port: UInt16(guest.port), connectTimeout: 5,
        login: HotlineLogin(login: "", password: "", username: "Visitor", iconID: 128)
      )
      #expect(await eventually { @MainActor in host.people.map(\.name) == ["Visitor"] ? true : nil } == true)
      await client.disconnect()
    }
  }

  // MARK: -

  /// A host with a folder and a keychain label of its own, on a free port on this Mac only, gone
  /// afterwards.
  private func withHost(port: UInt16? = nil, _ body: (ServerHost) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Hotline Server Test \(UUID())")
    let label = "Hotline Server Test \(UUID())"
    let host = ServerHost(folder: HotlineServerFolder(url: folder), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = port ?? UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: folder)
    }
    do {
      try await body(host)
    } catch {
      await host.closeForTesting()
      throw error
    }
    await host.closeForTesting()
  }

  private func connect(to host: ServerHost, name: String, login: String = "", password: String = "") async throws -> TestClient {
    let client = try await HotlineClient.connect(
      host: "127.0.0.1", port: host.configuration.port, connectTimeout: 5,
      login: HotlineLogin(login: login, password: password, username: name, iconID: 128)
    )
    return await TestClient(client: client)
  }
}

/// How many times a test's tracker was asked for its list.
actor TrackerAsks {
  private(set) var count = 0

  func add() {
    self.count += 1
  }
}
