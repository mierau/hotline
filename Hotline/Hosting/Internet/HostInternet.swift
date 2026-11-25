#if os(macOS)
import Foundation
import Observation

/// The server, reached from the internet: the router this Mac's behind asked to let people
/// through to it while it runs, or the ports the host forwarded themselves; the address it's
/// reached at; a name kept pointed there; and a domain of the host's own, checked to point there.
/// `ServerHost` keeps it in step with the server, and Settings shows how it's going.
@MainActor @Observable
final class HostInternet {
  enum Status: Equatable {
    /// Not wanted, or the server's off.
    case off
    /// Asking the router, or finding the address, for ports forwarded by hand.
    case opening
    /// People on the internet can connect, at `address`, on the ports the router opened, by
    /// the port the server listens on.
    case open(address: String, ports: [UInt16: UInt16])
    /// It couldn't be opened, saying why, with the address the internet knows this Mac by, if
    /// that could be found another way, for opening the ports by hand.
    case failed(HotlineServerPortMapper.Failure, address: String?)
  }

  enum NameStatus: Equatable {
    /// No name's used.
    case off
    case updating
    /// Pointed at the server, as of then.
    case updated(Date)
    case failed(String)
  }

  /// Where the host's own domain points, as far as it's been checked.
  enum DomainStatus: Equatable {
    /// None's used, or there's no address yet to check it against.
    case off
    case checking
    case checked(DomainCheck)
  }

  /// What looking up a domain found, against the address the internet knows this Mac by.
  enum DomainCheck: Equatable {
    /// It points there, or at this Mac on its own network, as a DNS server on it can have it
    /// answer for the people there.
    case pointsHere
    /// It points somewhere else, at these addresses, as it does before its record's added or
    /// changed, and for a while after, until that's reached everyone.
    case pointsElsewhere([String])
    /// It points at these addresses, which can't be told apart from here, as the address the
    /// internet knows this Mac by isn't known.
    case pointsAt([String])
    /// It has no record yet.
    case notFound
    /// It couldn't be looked up.
    case failed
  }

  /// What the router said of its address while the server was off, for showing ahead of turning
  /// it on: the address people on the internet would reach the server at, and why they couldn't,
  /// when that's sure from the address alone.
  struct Ahead: Equatable {
    var address: String?
    /// Its address is shared, or it's behind another router, either of which stays so once it's
    /// asked to open the ports.
    var problem: HotlineServerPortMapper.Failure?
  }

  private(set) var status: Status = .off
  private(set) var nameStatus: NameStatus = .off
  private(set) var domainStatus: DomainStatus = .off
  /// What `lookAhead()` found, which is only for while the server's off.
  private(set) var ahead: Ahead?

  @ObservationIgnored private var mapper: HotlineServerPortMapper?
  @ObservationIgnored private var watching: Task<Void, Never>?
  @ObservationIgnored private var mappedPorts: [UInt16] = []
  /// Whether `mappedPorts` were forwarded by the host, rather than asked of the router.
  @ObservationIgnored private var mappedByHand = false
  @ObservationIgnored private var settings = HotlineServerConfiguration.Internet()
  @ObservationIgnored private var folder: HotlineServerFolder?
  @ObservationIgnored private var server: HotlineServer?
  @ObservationIgnored private var listening = HotlineServerStatus()
  /// The name, and the address it was last pointed at, so it's only pointed again when either
  /// changes.
  @ObservationIgnored private var named: (host: String, address: String)?
  @ObservationIgnored private var naming: Task<Void, Never>?
  /// How long to wait before asking the name service again after it couldn't be reached: five
  /// minutes, as DuckDNS's own scripts ask, then twice as long each time, up to an hour.
  @ObservationIgnored private var nameRetryDelay = HostInternet.firstNameRetryDelay
  static let firstNameRetryDelay: Duration = .seconds(300)
  static let longestNameRetryDelay: Duration = .seconds(3600)
  @ObservationIgnored private var lookingUp: Task<Void, Never>?
  @ObservationIgnored private var checkingDomain: Task<Void, Never>?
  /// The address the host's own domain was last checked against.
  @ObservationIgnored private var domainCheckedAddress: String?
  /// Whether it asks the router, or services on the internet, anything, which a test's never does.
  @ObservationIgnored private let reachesOut: Bool
  /// Finds the address the internet knows this Mac by, which a test's is given instead.
  @ObservationIgnored var findAddress: @Sendable () async -> String?
  /// Asks the router for its address alone, which a test's is told instead.
  @ObservationIgnored var askRouter: @Sendable () async -> HotlineServerPortMapper.Address
  /// When `ahead` was found, as it's asked again only after a while.
  @ObservationIgnored private var lookedAheadAt: ContinuousClock.Instant?
  @ObservationIgnored private var lookingAhead = false
  /// Looks up where a domain points, which a test's is told instead.
  @ObservationIgnored var lookUp: @Sendable (String) async -> HotlineServerNameService.Lookup

  init(reachesOut: Bool = true) {
    self.reachesOut = reachesOut
    if reachesOut {
      self.findAddress = { await HostInternet.publicAddress() }
      self.askRouter = { await HotlineServerPortMapper.askAddress() }
      self.lookUp = { host in await HotlineServerNameService.lookUp(host) }
    } else {
      self.findAddress = { nil }
      self.askRouter = { .unreachable(.noAnswer) }
      self.lookUp = { _ in .failed }
    }
  }

  // MARK: - Keeping In Step

  /// Brings it in line with the server: the router's asked to open the ports it listens on while
  /// it runs with the internet on, and let go of otherwise, unless the host forwarded them.
  func update(server: HotlineServer?, isRunning: Bool, listening: HotlineServerStatus, settings: HotlineServerConfiguration.Internet, folder: HotlineServerFolder) {
    let old = self.settings
    self.server = server
    self.settings = settings
    self.folder = folder
    self.listening = listening

    // Nothing's asked of the router for a server that won't be on the internet.
    if !settings.isOn {
      self.ahead = nil
      self.lookedAheadAt = nil
    }
    let ports = isRunning && settings.isOn ? Self.ports(of: listening) : []
    if ports != self.mappedPorts || settings.forwardedByHand != self.mappedByHand {
      self.stopMapping()
      self.mappedPorts = ports
      self.mappedByHand = settings.forwardedByHand
      if ports.isEmpty {
        self.status = .off
      } else if settings.forwardedByHand {
        self.startFindingAddress(for: ports)
      } else {
        self.startMapping(ports)
      }
    }
    if settings.name != old.name || settings.usesName != old.usesName {
      self.naming?.cancel()
      self.nameRetryDelay = Self.firstNameRetryDelay
      // Pointed where it was, it's still pointed there.
      if self.named?.host != settings.name?.host {
        self.named = nil
      }
      if let address = self.address {
        self.point(at: address)
      } else {
        self.nameStatus = .off
      }
    }
    if settings.ownDomain != old.ownDomain || settings.usesName != old.usesName {
      self.checkDomain()
    } else {
      self.addressMayHaveChanged()
    }
  }

  /// The ports to open for a server listening as `status` says: its secure port, and the plain
  /// one, while older apps can connect, each with its file transfers' port, the one after.
  nonisolated static func ports(of status: HotlineServerStatus) -> [UInt16] {
    var ports: [UInt16] = []
    if let port = status.port, !status.refusesUnencrypted, port < .max {
      ports += [port, port + 1]
    }
    if let port = status.encryptedPort, port < .max {
      ports += [port, port + 1]
    }
    return ports
  }

  private func startMapping(_ ports: [UInt16]) {
    self.status = .opening
    guard self.reachesOut else {
      return
    }
    let mapper = HotlineServerPortMapper(ports: ports)
    self.mapper = mapper
    self.watching = Task { [weak self, states = mapper.states] in
      for await state in states {
        self?.handle(state)
      }
    }
  }

  /// Finds the address the internet knows this Mac by, for ports the host forwarded to it
  /// themselves, which are open there, as the same ports, once it's found, and again every so
  /// often, as it can change, which the router would otherwise say.
  private func startFindingAddress(for ports: [UInt16]) {
    self.status = .opening
    let open = Dictionary(ports.map { ($0, $0) }, uniquingKeysWith: { first, _ in first })
    let findAddress = self.findAddress
    self.watching = Task { [weak self] in
      while !Task.isCancelled {
        let address = await findAddress()
        guard !Task.isCancelled else {
          return
        }
        if let address, let self, self.status != .open(address: address, ports: open) {
          self.handle(.open(address: address, ports: open))
        }
        try? await Task.sleep(for: address == nil ? .seconds(60) : .seconds(600))
      }
    }
  }

  /// Asks the router again, when it couldn't open the ports, as it may once its settings are
  /// changed. Ports forwarded by hand aren't asked about.
  func tryAgain() {
    guard case .failed = self.status, !self.mappedByHand, !self.mappedPorts.isEmpty else {
      return
    }
    let ports = self.mappedPorts
    self.stopMapping()
    self.startMapping(ports)
  }

  private func stopMapping() {
    self.watching?.cancel()
    self.watching = nil
    self.mapper?.stop()
    self.mapper = nil
    self.lookingUp?.cancel()
    self.lookingUp = nil
    if let server = self.server {
      Task { await server.advertise(publicPorts: HotlineServer.PublicPorts()) }
    }
  }

  /// Takes what came of asking the router, as it changes.
  func handle(_ state: HotlineServerPortMapper.State) {
    switch state {
    case .opening:
      self.status = .opening
    case .open(let address, let ports):
      self.status = .open(address: address, ports: ports)
      // Trackers list it with the ports people reach it on, if the router moved them.
      let listening = self.listening
      let outside = HotlineServer.PublicPorts(
        plain: listening.port.flatMap { ports[$0] }.flatMap { $0 == listening.port ? nil : $0 },
        secure: listening.encryptedPort.flatMap { ports[$0] }.flatMap { $0 == listening.encryptedPort ? nil : $0 }
      )
      if let server = self.server {
        Task { await server.advertise(publicPorts: outside) }
      }
      self.point(at: address)
    case .failed(let failure):
      self.status = .failed(failure, address: nil)
      // The address is worth knowing anyway, to open the ports by hand, but not when it's one the
      // provider shares, which can't be reached however they're opened.
      if case .sharedAddress = failure {
        break
      }
      self.lookUpAddress(for: failure)
    }
    self.addressMayHaveChanged()
  }

  /// Finds the address the internet knows this Mac by, when the router can't say, and points the
  /// name there, in case the ports are opened by hand.
  private func lookUpAddress(for failure: HotlineServerPortMapper.Failure) {
    self.lookingUp?.cancel()
    let findAddress = self.findAddress
    self.lookingUp = Task { [weak self] in
      guard let address = await findAddress(), !Task.isCancelled, let self, self.status == .failed(failure, address: nil) else {
        return
      }
      self.status = .failed(failure, address: address)
      self.point(at: address)
      self.addressMayHaveChanged()
    }
  }

  /// The address the internet knows this Mac by, as Cloudflare sees it over HTTPS, which no relay
  /// carries, so it's this Mac's. Asked only when the router can't say.
  nonisolated static func publicAddress(session: URLSession = HotlineServerNameService.session) async -> String? {
    guard let url = URL(string: "https://1.1.1.1/cdn-cgi/trace"), let (data, _) = try? await session.data(from: url) else {
      return nil
    }
    return Self.address(inTrace: String(decoding: data.prefix(4_096), as: UTF8.self))
  }

  /// The address in a Cloudflare trace, from its "ip=" line, if it's an IPv4 address.
  nonisolated static func address(inTrace trace: String) -> String? {
    for line in trace.split(separator: "\n") where line.hasPrefix("ip=") {
      let address = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
      let parts = address.split(separator: ".")
      guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else {
        return nil
      }
      return address
    }
    return nil
  }

  // MARK: - Its Name

  /// Points the name at `address`, if one's used, and it isn't pointed there already. The service
  /// is asked only then, as the address changes, never on a schedule. One the service couldn't be
  /// reached for is tried again in a while, longer each time; one it refused isn't, as only a new
  /// name or token can change its answer, and changing either asks again.
  private func point(at address: String) {
    guard self.settings.usesName, let name = self.settings.name else {
      self.nameStatus = .off
      return
    }
    if self.named?.host == name.host, self.named?.address == address {
      if case .updated = self.nameStatus {
        return
      }
      self.nameStatus = .updated(.now)
      return
    }
    guard self.reachesOut else {
      return
    }
    guard let token = self.folder?.loadNameToken() else {
      self.nameStatus = .failed("Add your DuckDNS token to use \(name.host).")
      return
    }
    self.nameStatus = .updating
    self.naming?.cancel()
    self.naming = Task { [weak self] in
      do {
        try await HotlineServerNameService.update(name, token: token, address: address)
        guard !Task.isCancelled, let self else {
          return
        }
        self.named = (name.host, address)
        self.nameStatus = .updated(.now)
        self.nameRetryDelay = Self.firstNameRetryDelay
      } catch {
        guard !Task.isCancelled, let self else {
          return
        }
        self.nameStatus = .failed(Self.describe(error, for: name))
        guard error as? HotlineServerNameService.Failure != .refused else {
          return
        }
        let delay = self.nameRetryDelay
        self.nameRetryDelay = min(delay * 2, Self.longestNameRetryDelay)
        try? await Task.sleep(for: delay)
        if !Task.isCancelled {
          self.point(at: address)
        }
      }
    }
  }

  /// Checks a name and its token with the service, pointing the name at this Mac as it does, and
  /// throws, saying why, when the service won't.
  func check(_ name: HotlineServerConfiguration.Name, token: String) async throws {
    do {
      try await HotlineServerNameService.update(name, token: token, address: self.address)
    } catch {
      throw NameFailure(message: Self.describe(error, for: name))
    }
    self.named = self.address.map { (name.host, $0) }
    self.nameStatus = .updated(.now)
    self.nameRetryDelay = Self.firstNameRetryDelay
  }

  struct NameFailure: LocalizedError {
    let message: String

    var errorDescription: String? {
      self.message
    }
  }

  nonisolated static func describe(_ error: any Error, for name: HotlineServerConfiguration.Name) -> String {
    switch error {
    case HotlineServerNameService.Failure.refused:
      return "DuckDNS didn't accept \(name.host) with that token. Check both at duckdns.org."
    case HotlineServerNameService.Failure.unreachable(let reason):
      return "DuckDNS couldn't be reached. \(reason)"
    default:
      return error.localizedDescription
    }
  }

  // MARK: - Your Own Domain

  /// Checks where the host's own domain points, against the address the internet knows this Mac
  /// by, and again every so often until it points here, as a record that's just been added or
  /// changed takes a while to reach everyone, and so does a new address for the name it points at.
  private func checkDomain() {
    self.checkingDomain?.cancel()
    self.checkingDomain = nil
    let address = self.address
    self.domainCheckedAddress = address
    guard self.settings.usesName, let domain = self.settings.ownDomain, address != nil else {
      self.domainStatus = .off
      return
    }
    self.domainStatus = .checking
    let lookUp = self.lookUp
    self.checkingDomain = Task { [weak self] in
      var wait = Duration.seconds(60)
      while !Task.isCancelled {
        let lookup = await lookUp(domain.host)
        guard !Task.isCancelled, let pointsHere = self?.handle(lookup, of: domain), !pointsHere else {
          return
        }
        try? await Task.sleep(for: wait)
        wait = min(wait * 2, .seconds(600))
      }
    }
  }

  /// Checks the host's own domain again when the address it should point at has changed.
  private func addressMayHaveChanged() {
    if self.address != self.domainCheckedAddress {
      self.checkDomain()
    }
  }

  /// Takes what looking up the host's own domain found, saying whether it points here.
  @discardableResult
  func handle(_ lookup: HotlineServerNameService.Lookup, of domain: HotlineServerConfiguration.Domain) -> Bool {
    guard self.settings.usesName, domain == self.settings.ownDomain else {
      return false
    }
    let check = Self.check(lookup, address: self.address, local: Self.localAddresses)
    self.domainStatus = .checked(check)
    return check == .pointsHere
  }

  /// What a lookup says of where a domain points, against `address`, the one the internet knows
  /// this Mac by, if that's known, and this Mac's own on its networks. It points here only if
  /// every address it has is one of them, as people would otherwise reach somewhere else as often
  /// as not.
  nonisolated static func check(_ lookup: HotlineServerNameService.Lookup, address: String?, local: [String]) -> DomainCheck {
    switch lookup {
    case .found(let addresses):
      guard !addresses.isEmpty else {
        return .notFound
      }
      let elsewhere = addresses.filter { $0 != address && !local.contains($0) }
      if elsewhere.isEmpty {
        return .pointsHere
      }
      return address == nil ? .pointsAt(addresses) : .pointsElsewhere(elsewhere)
    case .notFound:
      return .notFound
    case .failed:
      return .failed
    }
  }

  // MARK: - Before It's On

  /// Finds, while the server's off, the address people on the internet would reach it at, for
  /// Settings to show before it's turned on: the router's asked for its address alone, which
  /// opens nothing, and Cloudflare, as when it's on, only when the router can't say. It's asked
  /// again, as it can change, once a minute's gone by.
  func lookAhead() async {
    guard self.status == .off, !self.lookingAhead else {
      return
    }
    if self.ahead != nil, let at = self.lookedAheadAt, ContinuousClock.now - at < .seconds(60) {
      return
    }
    self.lookingAhead = true
    defer { self.lookingAhead = false }

    let ahead: Ahead
    switch await self.askRouter() {
    case .reachable(let address):
      ahead = Ahead(address: address)
    case .unreachable(.sharedAddress(let address)):
      // No one outside can reach a shared address, so it isn't shown, as when the server's on.
      ahead = Ahead(problem: .sharedAddress(address))
    case .unreachable(let failure):
      // The address is still worth knowing, to open the ports by hand. A router that doesn't say
      // may still open them once it's asked to, but one behind another router won't.
      ahead = Ahead(address: await self.findAddress(), problem: failure == .doubleNAT ? .doubleNAT : nil)
    }
    self.lookedAheadAt = .now
    // The server may have come on meanwhile, and then its own answer's the one that counts.
    if self.status == .off {
      self.ahead = ahead
    }
  }

  // MARK: - Showing It

  /// The address people on the internet reach the server at, or would, before it's on, as far as
  /// it's known.
  var expectedAddress: String? {
    self.status == .off ? self.ahead?.address : self.address
  }

  /// The address people on the internet reach it at, while the router's opened its ports, or
  /// that's been found another way.
  var address: String? {
    switch self.status {
    case .open(let address, _):
      address
    case .failed(_, let address):
      address
    default:
      nil
    }
  }

  /// What people on the internet connect to, while the ports are open: the host's own domain,
  /// once it's found to point here, or the name, once it's pointed here, or the address.
  var host: String? {
    guard case .open(let address, _) = self.status else {
      return nil
    }
    if self.settings.usesName {
      if let domain = self.settings.ownDomain, self.domainStatus == .checked(.pointsHere) {
        return domain.host
      }
      if let name = self.settings.name, case .updated = self.nameStatus {
        return name.host
      }
    }
    return address
  }

  /// The domain people will connect with, while one's used and isn't known not to work: the host's
  /// own, unless it's been found to point elsewhere, or else the name, unless pointing it here
  /// failed. It's what's shown before the server's on, or while the router hasn't let people in,
  /// when `host` has nothing to say.
  var domainInUse: String? {
    guard self.settings.usesName else {
      return nil
    }
    if let domain = self.settings.ownDomain {
      switch self.domainStatus {
      case .checked(.pointsElsewhere), .checked(.notFound):
        break
      default:
        return domain.host
      }
    }
    if let name = self.settings.name {
      if case .failed = self.nameStatus {
        return nil
      }
      return name.host
    }
    return nil
  }

  /// The port people on the internet reach `port` on.
  func outsidePort(_ port: UInt16) -> UInt16 {
    if case .open(_, let ports) = self.status, let outside = ports[port] {
      return outside
    }
    return port
  }

  /// This Mac's own address on its network, which the router passes connections to, for opening
  /// the ports by hand.
  nonisolated static var localAddress: String? {
    self.localAddresses.first
  }

  /// This Mac's own IPv4 addresses, on each network it's on, but for link-local ones, which a
  /// router never sends anything to.
  nonisolated static var localAddresses: [String] {
    var interfaces: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&interfaces) == 0 else {
      return []
    }
    defer { freeifaddrs(interfaces) }
    var found: [String] = []
    var next = interfaces
    while let interface = next {
      defer { next = interface.pointee.ifa_next }
      let flags = Int32(interface.pointee.ifa_flags)
      guard let address = interface.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
            flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else {
        continue
      }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
        continue
      }
      let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
      if !text.hasPrefix("169.254."), !found.contains(text) {
        found.append(text)
      }
    }
    return found
  }
}
#endif
