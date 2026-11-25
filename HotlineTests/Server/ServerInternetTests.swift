import dnssd
import Foundation
import Network
import NetSocket
import os
import Testing
@testable import Hotline

/// Letting people on the internet connect: the router's ports, the address, links, trackers and
/// names. Nothing here asks a real router or service anything: what they'd say is given instead.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerInternetTests {
  // MARK: - The Router

  private typealias Reply = HotlineServerPortMapper.Reply

  /// 203.0.113.7, an address on the internet, in host byte order.
  private static let publicAddress: UInt32 = 203 << 24 | 0 << 16 | 113 << 8 | 7

  @Test func portsOpenOnceEachIsAtOneAddress() {
    let asked: [UInt16] = [5500, 5501, 5600, 5601]
    var replies: [UInt16: Reply] = [:]
    #expect(HotlineServerPortMapper.state(of: replies, asked: asked) == .opening)
    for port in asked.prefix(3) {
      replies[port] = Reply(error: 0, address: Self.publicAddress, externalPort: port)
    }
    #expect(HotlineServerPortMapper.state(of: replies, asked: asked) == .opening)
    replies[5601] = Reply(error: 0, address: Self.publicAddress, externalPort: 5601)
    #expect(HotlineServerPortMapper.state(of: replies, asked: asked) == .open(address: "203.0.113.7", ports: [5500: 5500, 5501: 5501, 5600: 5600, 5601: 5601]))
    // Still waiting for the network, with no address yet.
    let noAddress = replies.mapValues { Reply(error: 0, address: 0, externalPort: $0.externalPort) }
    #expect(HotlineServerPortMapper.state(of: noAddress, asked: asked) == .opening)
  }

  @Test func aRouterThatNeverAnswersIsSaidNotTo() {
    let asked: [UInt16] = [5600, 5601]
    let partly: [UInt16: Reply] = [5600: Reply(error: 0, address: Self.publicAddress, externalPort: 5600)]
    #expect(HotlineServerPortMapper.state(of: partly, asked: asked) == .opening)
    #expect(HotlineServerPortMapper.state(of: partly, asked: asked, timedOut: true) == .failed(.noAnswer))
    #expect(HotlineServerPortMapper.state(of: [:], asked: asked, timedOut: true) == .failed(.noAnswer))
    // An answer that comes after all is taken.
    var all = partly
    all[5601] = Reply(error: 0, address: Self.publicAddress, externalPort: 5601)
    #expect(HotlineServerPortMapper.state(of: all, asked: asked, timedOut: true) == .open(address: "203.0.113.7", ports: [5600: 5600, 5601: 5601]))
  }

  @Test func portsMovedTogetherStillWorkButNotApart() {
    let asked: [UInt16] = [5600, 5601]
    let together: [UInt16: Reply] = [5600: Reply(error: 0, address: Self.publicAddress, externalPort: 6600), 5601: Reply(error: 0, address: Self.publicAddress, externalPort: 6601)]
    #expect(HotlineServerPortMapper.state(of: together, asked: asked) == .open(address: "203.0.113.7", ports: [5600: 6600, 5601: 6601]))
    let apart: [UInt16: Reply] = [5600: Reply(error: 0, address: Self.publicAddress, externalPort: 6600), 5601: Reply(error: 0, address: Self.publicAddress, externalPort: 7000)]
    #expect(HotlineServerPortMapper.state(of: apart, asked: asked) == .failed(.portsMoved))
  }

  @Test func whyARouterCouldntOpenThemIsSaid() {
    let asked: [UInt16] = [5600, 5601]
    func failed(_ error: Int) -> HotlineServerPortMapper.State {
      HotlineServerPortMapper.state(of: [5600: Reply(error: Int32(error), address: 0, externalPort: 0)], asked: asked)
    }
    #expect(failed(kDNSServiceErr_NATPortMappingUnsupported) == .failed(.unsupported))
    #expect(failed(kDNSServiceErr_NATPortMappingDisabled) == .failed(.unsupported))
    #expect(failed(kDNSServiceErr_DoubleNAT) == .failed(.doubleNAT))
    #expect(failed(kDNSServiceErr_Unknown) == .failed(.other(Int32(kDNSServiceErr_Unknown))))

    // An address the provider shares, or a home network's, can't be reached from outside.
    for (address, shown) in [(UInt32(100 << 24 | 72 << 16 | 1), "100.72.0.1"), (UInt32(192 << 24 | 168 << 16 | 1 << 8 | 1), "192.168.1.1")] {
      let replies = Dictionary(uniqueKeysWithValues: asked.map { ($0, Reply(error: 0, address: address, externalPort: $0)) })
      #expect(HotlineServerPortMapper.state(of: replies, asked: asked) == .failed(.sharedAddress(shown)))
    }
    #expect(!HotlineServerPortMapper.isShared(Self.publicAddress))
    #expect(HotlineServerPortMapper.isShared(172 << 24 | 20 << 16))
    #expect(!HotlineServerPortMapper.isShared(172 << 24 | 32 << 16))
  }

  @Test func theRoutersAddressAloneIsReadAsItsPortsAre() {
    // Asked for its address alone, the router answers as it does for a port: for none, the 0th.
    func asked(_ address: UInt32, error: Int = 0) -> HotlineServerPortMapper.Address? {
      HotlineServerPortMapper.address(from: HotlineServerPortMapper.state(of: [0: Reply(error: Int32(error), address: address, externalPort: 0)], asked: [0]))
    }
    #expect(asked(Self.publicAddress) == .reachable("203.0.113.7"))
    #expect(asked(100 << 24 | 72 << 16 | 1) == .unreachable(.sharedAddress("100.72.0.1")))
    #expect(asked(0, error: kDNSServiceErr_DoubleNAT) == .unreachable(.doubleNAT))
    #expect(asked(0, error: kDNSServiceErr_NATPortMappingUnsupported) == .unreachable(.unsupported))
    // No address yet, as while the network comes up, is waited out.
    #expect(asked(0) == nil)
  }

  @MainActor
  @Test func yourAddressIsShownBeforeTheServersOn() async {
    let asks = OSAllocatedUnfairLock(initialState: 0)
    let internet = HostInternet(reachesOut: false)
    internet.askRouter = {
      asks.withLock { $0 += 1 }
      return .reachable("203.0.113.9")
    }
    internet.findAddress = { "198.51.100.1" }
    await internet.lookAhead()
    #expect(internet.ahead == HostInternet.Ahead(address: "203.0.113.9"))
    #expect(internet.expectedAddress == "203.0.113.9")
    // Nothing's open, so it isn't where anyone connects yet.
    #expect(internet.address == nil)
    #expect(internet.host == nil)
    // It's only asked again after a while.
    await internet.lookAhead()
    #expect(asks.withLock { $0 } == 1)

    // A router that can't say leaves it to Cloudflare.
    let quiet = HostInternet(reachesOut: false)
    quiet.findAddress = { "198.51.100.1" }
    await quiet.lookAhead()
    #expect(quiet.ahead == HostInternet.Ahead(address: "198.51.100.1"))

    // No one can reach a shared address, so it isn't shown, but why is.
    let shared = HostInternet(reachesOut: false)
    shared.askRouter = { .unreachable(.sharedAddress("100.72.0.1")) }
    shared.findAddress = { "198.51.100.1" }
    await shared.lookAhead()
    #expect(shared.ahead == HostInternet.Ahead(problem: .sharedAddress("100.72.0.1")))
    #expect(shared.expectedAddress == nil)

    // Behind another router, it's shown, for forwarding the ports by hand, and why it won't open.
    let behind = HostInternet(reachesOut: false)
    behind.askRouter = { .unreachable(.doubleNAT) }
    behind.findAddress = { "198.51.100.1" }
    await behind.lookAhead()
    #expect(behind.ahead == HostInternet.Ahead(address: "198.51.100.1", problem: .doubleNAT))

    // Kept off the internet, nothing's kept of it.
    let folder = HotlineServerFolder(url: FileManager.default.temporaryDirectory.appending(component: "Hotline Server Ahead \(UUID())"))
    internet.update(server: nil, isRunning: false, listening: HotlineServerStatus(), settings: HotlineServerConfiguration.Internet(), folder: folder)
    #expect(internet.ahead == nil)
    #expect(internet.expectedAddress == nil)
  }

  @Test func onlyThePortsItListensOnAreOpened() {
    var status = HotlineServerStatus()
    status.isRunning = true
    status.port = 5500
    status.encryptedPort = 5600
    #expect(HostInternet.ports(of: status) == [5500, 5501, 5600, 5601])
    // Older apps can't connect, so their port's left closed.
    status.refusesUnencrypted = true
    #expect(HostInternet.ports(of: status) == [5600, 5601])
  }

  @Test func theAddressIsReadFromCloudflaresTrace() {
    #expect(HostInternet.address(inTrace: "fl=123\nh=1.1.1.1\nip=203.0.113.7\nts=1\n") == "203.0.113.7")
    #expect(HostInternet.address(inTrace: "ip=2001:db8::1\n") == nil)
    #expect(HostInternet.address(inTrace: "ip=203.0.113.700\n") == nil)
    #expect(HostInternet.address(inTrace: "nothing") == nil)
  }

  // MARK: - Names

  @Test func namesAreOnlyThoseAServiceGives() throws {
    #expect(HotlineServerConfiguration.Name(" RustyModem ")?.label == "rustymodem")
    #expect(HotlineServerConfiguration.Name("rusty-modem.duckdns.org")?.host == "rusty-modem.duckdns.org")
    for bad in ["", "-rusty", "rusty-", "rusty modem", "rüsty", "rusty.modem", String(repeating: "a", count: 64)] {
      #expect(HotlineServerConfiguration.Name(bad) == nil, "\(bad)")
    }

    // One in a file that isn't is left out, and so is using it.
    let json = #"{"isOn": true, "usesName": true, "name": {"service": "duckDNS", "label": "not a name"}}"#
    let internet = try JSONDecoder().decode(HotlineServerConfiguration.Internet.self, from: Data(json.utf8))
    #expect(internet.isOn)
    #expect(internet.name == nil)
    #expect(!internet.usesName)
  }

  @Test func namesAreSuggestedFromTheServersOwn() {
    func suggestion(_ serverName: String) -> String? {
      HotlineServerConfiguration.Name.suggestion(for: serverName)
    }
    #expect(suggestion("The Rusty Modem") == "rustymodem")
    #expect(suggestion("Café Chat & Mac Stuff!") == "cafechatmacstuff")
    #expect(suggestion("Mac-Users of the World") == "mac-usersoftheworld")
    #expect(suggestion("--Cool--  Server--") == "cool-server")
    #expect(suggestion("Ｆｕｌｌ Ｗｉｄｔｈ 2") == "fullwidth2")
    // "The" alone is a name too.
    #expect(suggestion("The") == "the")
    #expect(suggestion("東京サーバー") == nil)
    #expect(suggestion("") == nil)
    let long = suggestion(String(repeating: "Modem ", count: 20))
    #expect(long?.count == 63)
    // Whatever's suggested is a name a service gives.
    for serverName in ["The Rusty Modem", "Café Chat & Mac Stuff!", "--Cool--  Server--", String(repeating: "a-", count: 40)] {
      if let suggested = suggestion(serverName) {
        #expect(HotlineServerConfiguration.Name(suggested)?.label == suggested, "\(serverName)")
      }
    }
  }

  @Test func duckDNSIsAskedAsItsAPISays() throws {
    let name = try #require(HotlineServerConfiguration.Name("rustymodem"))
    let url = try #require(HotlineServerNameService.updateURL(for: name, token: "a1b2c3d4-0000-1111-2222-333344445555", address: "203.0.113.7"))
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(url.scheme == "https")
    #expect(url.host() == "www.duckdns.org")
    #expect(url.path() == "/update")
    #expect(items == [
      URLQueryItem(name: "domains", value: "rustymodem"),
      URLQueryItem(name: "token", value: "a1b2c3d4-0000-1111-2222-333344445555"),
      URLQueryItem(name: "ip", value: "203.0.113.7"),
    ])

    #expect(throws: Never.self) { try HotlineServerNameService.check("OK", from: .duckDNS) }
    #expect(throws: HotlineServerNameService.Failure.refused) { try HotlineServerNameService.check("KO\n", from: .duckDNS) }
    #expect(throws: HotlineServerNameService.Failure.self) { try HotlineServerNameService.check("<html>", from: .duckDNS) }

    #expect(HotlineServerNameService.token(" a1b2c3d4-0000-1111-2222-333344445555\n") == "a1b2c3d4-0000-1111-2222-333344445555")
    #expect(HotlineServerNameService.token("short") == nil)
    #expect(HotlineServerNameService.token("has a space in it") == nil)
  }

  // MARK: - Your Own Domain

  @Test func yourOwnDomainIsTakenAsDNSHasIt() throws {
    typealias Domain = HotlineServerConfiguration.Domain
    #expect(Domain(" Hotline.Example.COM. ")?.host == "hotline.example.com")
    #expect(Domain("my-server.example.co.uk")?.host == "my-server.example.co.uk")
    // A link typed in its place is taken for its domain.
    #expect(Domain("hotlines://hotline.example.com:5600/")?.host == "hotline.example.com")
    #expect(Domain("hotline.example.com/path?query")?.host == "hotline.example.com")
    // Addresses aren't domains, nor are names only a local network knows.
    for bad in ["", "example", "203.0.113.7", "macbook.local", "-bad.example.com", "bad-.example.com", "two..dots.com", "spa ce.example.com", "café.example.com", String(repeating: "a", count: 64) + ".com"] {
      #expect(Domain(bad) == nil, "\(bad)")
    }
    #expect(Domain("example.com")?.isBare == true)
    #expect(Domain("hotline.example.com")?.isBare == false)

    // In a file, it's just the domain, and one that isn't a domain is left out, and so is using
    // it, with nothing else to use.
    let json = #"{"isOn": true, "usesName": true, "ownDomain": "Hotline.Example.com"}"#
    let internet = try JSONDecoder().decode(HotlineServerConfiguration.Internet.self, from: Data(json.utf8))
    #expect(internet.ownDomain?.host == "hotline.example.com")
    #expect(internet.usesName)
    #expect(String(decoding: try JSONEncoder().encode(internet.ownDomain), as: UTF8.self) == #""hotline.example.com""#)
    let bad = try JSONDecoder().decode(HotlineServerConfiguration.Internet.self, from: Data(#"{"usesName": true, "ownDomain": "not a domain"}"#.utf8))
    #expect(bad.ownDomain == nil)
    #expect(!bad.usesName)
  }

  @Test func yourOwnDomainPointsHereOnlyWhenAllItsAddressesAreThisMacs() {
    let local = ["192.168.1.10"]
    #expect(HostInternet.check(.found(["203.0.113.7"]), address: "203.0.113.7", local: local) == .pointsHere)
    // A DNS server at home can answer with this Mac's address there.
    #expect(HostInternet.check(.found(["192.168.1.10"]), address: "203.0.113.7", local: local) == .pointsHere)
    #expect(HostInternet.check(.found(["198.51.100.4"]), address: "203.0.113.7", local: local) == .pointsElsewhere(["198.51.100.4"]))
    // Somewhere else as well, people would reach that as often as not.
    #expect(HostInternet.check(.found(["203.0.113.7", "198.51.100.4"]), address: "203.0.113.7", local: local) == .pointsElsewhere(["198.51.100.4"]))
    // Without this Mac's address, where it points can't be told apart from it.
    #expect(HostInternet.check(.found(["198.51.100.4"]), address: nil, local: local) == .pointsAt(["198.51.100.4"]))
    #expect(HostInternet.check(.found([]), address: "203.0.113.7", local: local) == .notFound)
    #expect(HostInternet.check(.notFound, address: "203.0.113.7", local: local) == .notFound)
    #expect(HostInternet.check(.failed, address: "203.0.113.7", local: local) == .failed)
  }

  @MainActor
  @Test func yourOwnDomainIsInLinksWhileItPointsHere() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Hotline Server Domain \(UUID())")
    let label = "Hotline Server Domain \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: folder)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: folder), keychainLabel: label, affectsThisMac: false)
    let records = Records()
    host.internet.lookUp = { records.lookUp($0) }
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
      $0.internet.isOn = true
      $0.internet.ownDomain = HotlineServerConfiguration.Domain("hotline.example.com")
      $0.internet.usesName = true
    }
    let port = host.configuration.port
    let secure = host.configuration.encryption.port
    let open = [port: port, port + 1: port + 1, secure: secure, secure + 1: secure + 1]
    await host.start()
    defer { Task { await host.stop() } }
    // There's nothing to check it against until the router says the address.
    #expect(host.internet.domainStatus == .off)

    records.set("hotline.example.com", .found(["203.0.113.7"]))
    host.internet.handle(.open(address: "203.0.113.7", ports: open))
    let pointsHere = await eventually { @MainActor in host.internet.domainStatus == .checked(.pointsHere) ? true : nil }
    #expect(pointsHere == true)
    #expect(host.link == "hotlines://hotline.example.com:\(secure)")
    #expect(host.linkForOlderApps == "hotline://hotline.example.com:\(port)")
    #expect(host.internetAddress == "hotline.example.com")

    // At a new address it doesn't point at yet, as with an A record, links have the address.
    host.internet.handle(.open(address: "198.51.100.4", ports: open))
    let elsewhere = await eventually { @MainActor in host.internet.domainStatus == .checked(.pointsElsewhere(["203.0.113.7"])) ? true : nil }
    #expect(elsewhere == true)
    #expect(host.link == "hotlines://198.51.100.4:\(secure)")
    #expect(host.internetAddress == "198.51.100.4")

    // Not used, it isn't checked.
    host.update { $0.internet.usesName = false }
    #expect(host.internet.domainStatus == .off)
    #expect(host.link == "hotlines://198.51.100.4:\(secure)")

    // Used again while the server's on, it's checked again, and in links once it points here.
    records.set("hotline.example.com", .found(["198.51.100.4"]))
    host.update { $0.internet.usesName = true }
    let pointsHereAgain = await eventually { @MainActor in host.internet.domainStatus == .checked(.pointsHere) ? true : nil }
    #expect(pointsHereAgain == true)
    #expect(host.isRunning)
    #expect(host.link == "hotlines://hotline.example.com:\(secure)")
    #expect(host.internetAddress == "hotline.example.com")
    await host.closeForTesting()
  }

  @MainActor
  @Test func settingDomainsLeavesWhetherTheyreUsedAlone() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Hotline Server Domains \(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let serverFolder = HotlineServerFolder(url: folder)
    let host = ServerHost(folder: serverFolder, keychainLabel: "Hotline Server Domains \(UUID())", affectsThisMac: false)
    #expect(!host.canUseDomain)

    // A DuckDNS domain that's emptied is forgotten, with its token.
    try serverFolder.saveNameToken("a1b2c3d4-0000-1111-2222-333344445555")
    host.update { $0.internet.name = HotlineServerConfiguration.Name("rustymodem") }
    #expect(host.canUseDomain)
    try await host.setDomains(duckDNS: nil, own: HotlineServerConfiguration.Domain("hotline.example.com"))
    #expect(host.configuration.internet.name == nil)
    #expect(serverFolder.loadNameToken() == nil)
    #expect(host.configuration.internet.ownDomain?.host == "hotline.example.com")
    #expect(!host.configuration.internet.usesName)
    #expect(host.canUseDomain)

    host.update { $0.internet.usesName = true }
    #expect(host.configuration.internet.usesName)
    // With neither, there's nothing to use.
    try await host.setDomains(duckDNS: nil, own: nil)
    #expect(!host.configuration.internet.usesName)
    #expect(!host.canUseDomain)
  }

  /// What the Domain Name sheet sets up is used, and is where people connect, even before the
  /// server's on, until it's stopped, which keeps it.
  @MainActor
  @Test func aDomainSetUpIsUsedUntilItsStopped() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Hotline Server Domains \(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let host = ServerHost(folder: HotlineServerFolder(url: folder), keychainLabel: "Hotline Server Domains \(UUID())", affectsThisMac: false)
    host.update { $0.internet.isOn = true }
    let domain = try #require(HotlineServerConfiguration.Domain("hotline.example.com"))

    try await host.useDomains(duckDNS: nil, own: domain)
    #expect(host.configuration.internet.usesName)
    #expect(host.internetAddress == "hotline.example.com")

    host.stopUsingDomains()
    #expect(!host.configuration.internet.usesName)
    #expect(host.configuration.internet.ownDomain == domain)
    #expect(host.internetAddress == nil)

    // Used again, then emptied, there's nothing to use.
    try await host.useDomains(duckDNS: nil, own: domain)
    #expect(host.configuration.internet.usesName)
    try await host.useDomains(duckDNS: nil, own: nil)
    #expect(!host.configuration.internet.usesName)
    #expect(!host.configuration.internet.hasDomain)
  }

  /// A domain in use when Hotline last quit is where people connect as soon as it opens, before
  /// the server's on, as Domain name says it's used.
  @MainActor
  @Test func aDomainInUseIsShownAsHotlineOpens() throws {
    let cases: [(HotlineServerConfiguration.Internet, String)] = [
      (.init(isOn: true, name: HotlineServerConfiguration.Name("rustymodem"), usesName: true), "rustymodem.duckdns.org"),
      (.init(isOn: true, ownDomain: HotlineServerConfiguration.Domain("hotline.example.com"), usesName: true), "hotline.example.com"),
    ]
    for (internet, address) in cases {
      let folder = HotlineServerFolder(url: FileManager.default.temporaryDirectory.appending(component: "Hotline Server Domains \(UUID())"))
      defer { try? FileManager.default.removeItem(at: folder.url) }
      var configuration = HotlineServerConfiguration()
      configuration.internet = internet
      try folder.save(configuration)

      let host = ServerHost(folder: folder, keychainLabel: "Hotline Server Domains \(UUID())", affectsThisMac: false)
      #expect(host.configuration.internet.usesName)
      #expect(host.internetAddress == address)
    }
  }

  @MainActor
  @Test func portsForwardedByHandAreOpenAtTheAddressFound() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Hotline Server By Hand \(UUID())")
    let label = "Hotline Server By Hand \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: folder)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: folder), keychainLabel: label, affectsThisMac: false)
    host.internet.findAddress = { "203.0.113.7" }
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
      $0.internet.isOn = true
      $0.internet.forwardedByHand = true
    }
    let port = host.configuration.port
    let secure = host.configuration.encryption.port
    await host.start()
    defer { Task { await host.stop() } }
    let open = await eventually { @MainActor in host.linksFromAnywhere ? true : nil }
    #expect(open == true)
    #expect(host.internet.status == .open(address: "203.0.113.7", ports: [port: port, port + 1: port + 1, secure: secure, secure + 1: secure + 1]))
    #expect(host.link == "hotlines://203.0.113.7:\(secure)")

    // Back to asking the router, it waits for it, as a test's host never asks.
    host.update { $0.internet.forwardedByHand = false }
    #expect(host.internet.status == .opening)
    #expect(!host.linksFromAnywhere)
    await host.closeForTesting()
  }

  /// DNS records, as a test has them, for looking up.
  private final class Records: Sendable {
    private let records = OSAllocatedUnfairLock<[String: HotlineServerNameService.Lookup]>(initialState: [:])

    func set(_ host: String, _ lookup: HotlineServerNameService.Lookup) {
      self.records.withLock { $0[host] = lookup }
    }

    func lookUp(_ host: String) -> HotlineServerNameService.Lookup {
      self.records.withLock { $0[host] ?? .notFound }
    }
  }

  @Test func aNamesTokenIsKeptWithTheKeyAndPrivate() throws {
    let folder = HotlineServerFolder(url: FileManager.default.temporaryDirectory.appending(component: "Server-\(UUID())"))
    defer { try? FileManager.default.removeItem(at: folder.url) }
    #expect(folder.loadNameToken() == nil)
    try folder.saveNameToken("a1b2c3d4-0000-1111-2222-333344445555")
    #expect(folder.loadNameToken() == "a1b2c3d4-0000-1111-2222-333344445555")
    let permissions = try FileManager.default.attributesOfItem(atPath: folder.nameTokenURL.path(percentEncoded: false))[.posixPermissions] as? Int
    #expect(permissions == 0o600)
    #expect(folder.nameTokenURL.deletingLastPathComponent() == folder.identityURL)
    try folder.saveNameToken(nil)
    #expect(folder.loadNameToken() == nil)
  }

  // MARK: - Links and Trackers

  @MainActor
  @Test func linksReachPeopleAnywhereOnceThePortsAreOpen() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Hotline Server Internet \(UUID())")
    let label = "Hotline Server Internet \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: folder)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: folder), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
      $0.internet.isOn = true
    }
    let port = host.configuration.port
    let secure = host.configuration.encryption.port
    #expect(host.internet.status == .off)
    await host.start()
    defer { Task { await host.stop() } }
    // A test's host never asks the router, so it waits as it would for one.
    #expect(host.internet.status == .opening)
    #expect(!host.linksFromAnywhere)
    #expect(host.link == host.localLink)

    host.internet.handle(.open(address: "203.0.113.7", ports: [port: port, port + 1: port + 1, secure: secure, secure + 1: secure + 1]))
    #expect(host.linksFromAnywhere)
    #expect(host.link == "hotlines://203.0.113.7:\(secure)")
    #expect(host.linkForOlderApps == "hotline://203.0.113.7:\(port)")
    #expect(host.localLink?.contains(".local") == true)

    // Ports the router moved are the ones links say.
    host.internet.handle(.open(address: "203.0.113.7", ports: [port: 7_000, port + 1: 7_001, secure: 7_100, secure + 1: 7_101]))
    #expect(host.link == "hotlines://203.0.113.7:7100")

    host.internet.handle(.failed(.unsupported))
    #expect(!host.linksFromAnywhere)
    // Turned off, it lets go.
    host.update { $0.internet.isOn = false }
    #expect(host.internet.status == .off)
    await host.closeForTesting()
  }

  @MainActor
  @Test func theRouterIsAskedAgainOnlyAfterItCouldnt() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Hotline Server Again \(UUID())")
    let label = "Hotline Server Again \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: folder)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: folder), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
      $0.internet.isOn = true
    }
    // Off, there's nothing to ask.
    host.internet.tryAgain()
    #expect(host.internet.status == .off)

    let port = host.configuration.port
    let secure = host.configuration.encryption.port
    await host.start()
    defer { Task { await host.stop() } }
    #expect(host.internet.status == .opening)

    // Once it couldn't, it's asked again, and waited for, as a test's host never asks.
    host.internet.handle(.failed(.unsupported))
    #expect(host.internet.status == .failed(.unsupported, address: nil))
    host.internet.tryAgain()
    #expect(host.internet.status == .opening)

    // Open, it's left as it is.
    let ports: [UInt16: UInt16] = [port: port, port + 1: port + 1, secure: secure, secure + 1: secure + 1]
    host.internet.handle(.open(address: "203.0.113.7", ports: ports))
    host.internet.tryAgain()
    #expect(host.internet.status == .open(address: "203.0.113.7", ports: ports))
    await host.closeForTesting()
  }

  @Test func trackersListTheServerWithThePortsPeopleReachItOn() async throws {
    let tracker = try await FakeTracker.start()
    let local = try await LocalServer.start(trackerTiming: (.milliseconds(300), .milliseconds(50))) {
      $0.listsOnTrackers = true
      $0.trackers = [.init(host: "127.0.0.1", port: tracker.port)]
    }
    defer { Task { await local.stop() } }
    _ = await eventually { tracker.packets.first }

    await local.server.advertise(publicPorts: HotlineServer.PublicPorts(plain: 6_500, secure: 6_600))
    let moved = await eventually {
      tracker.packets.last { $0.read(UInt16.self, at: 2, endian: .big) == 6_500 }
    }
    #expect(moved?.read(UInt16.self, at: 6, endian: .big) == 6_600)

    // Back to the ports it listens on.
    await local.server.advertise(publicPorts: HotlineServer.PublicPorts())
    let back = await eventually {
      tracker.packets.last { $0.read(UInt16.self, at: 2, endian: .big) == local.port }
    }
    #expect(back != nil)
  }

  @Test func internetSettingsAreSavedAndReadBack() throws {
    let folder = HotlineServerFolder(url: FileManager.default.temporaryDirectory.appending(component: "Server-\(UUID())"))
    defer { try? FileManager.default.removeItem(at: folder.url) }
    var configuration = HotlineServerConfiguration()
    configuration.internet = .init(isOn: true, forwardedByHand: true, name: HotlineServerConfiguration.Name("rustymodem"), ownDomain: HotlineServerConfiguration.Domain("hotline.example.com"), usesName: true)
    try folder.save(configuration)
    #expect(try folder.loadConfiguration().internet == configuration.internet)
  }
}
