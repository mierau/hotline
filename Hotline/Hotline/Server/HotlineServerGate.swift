#if os(macOS)
import Foundation
import Network
import os

/// The first line against floods: which new connections are taken at all, decided as each one
/// arrives, before any TLS work or anything is read from it. One address can only connect so
/// often, and have so many connections at once, and the server only takes so many new ones a
/// second from everyone together.
///
/// IPv6 addresses count by their /64 network, as one machine usually has a whole one, and could
/// otherwise come back from a new address each time, and by their /48 too, which one home or
/// office usually has, for limits several times one address's. Connections from this Mac aren't
/// held to the limits for one address, as they can be many people's, when something on this Mac
/// passes connections along from elsewhere, but they count toward the limits for everyone
/// together, with a little room kept back for them, so the host can always come in.
final class HotlineServerGate: Sendable {
  struct Limits: Sendable, Equatable {
    var newPerMinutePerAddress: Int
    var newPerSecond: Int
    var openPerAddress: Int
    var openInAll: Int
    /// How long a connection that's been let in has to be handed over, once it's ready, as its
    /// TLS is set up, before it's taken never to have arrived.
    var arrivingFor: Duration = .seconds(15)
    /// Whether only connections from this Mac and the networks it's on are taken, as while the
    /// internet isn't let in, however they get here.
    var onlyThisNetwork = false
  }

  private struct State {
    var limits: Limits
    /// When each address group last connected, within the last minute.
    var attempts: [String: [ContinuousClock.Instant]] = [:]
    /// When anyone connected, within the last second.
    var recent: [ContinuousClock.Instant] = []
    /// Connections open now, by address group.
    var open: [String: Int] = [:]
    var openInAll = 0
    /// Transfer connections open now, and transfers offered, which they can be for, by address
    /// group, and in all.
    var transfersOpen: [String: Int] = [:]
    var transfersOpenInAll = 0
    var offered: [String: Int] = [:]
    var offeredInAll = 0
    /// Transfer connections let in and not handed over yet, as their TLS is set up, with what
    /// they count in, and when. Those that never are, as when TLS fails, are forgotten after
    /// `arrivingFor`.
    var transfersArriving: [(keys: [String], at: ContinuousClock.Instant)] = []
    /// When transfer connections for nothing offered came, within the last second, and by
    /// address group within the last minute: their own, so they never use up what people
    /// connecting have.
    var recentTransfers: [ContinuousClock.Instant] = []
    var transferAttempts: [String: [ContinuousClock.Instant]] = [:]
    /// When transfer connections named nothing that was offered to them, by address group, within
    /// the last minute.
    var failedClaims: [String: [ContinuousClock.Instant]] = [:]

    /// Transfer connections counting in `key`: open, and on their way.
    func transfers(in key: String) -> Int {
      self.transfersOpen[key, default: 0] + self.transfersArriving.count { $0.keys.contains(key) }
    }

    var transfersInAll: Int {
      self.transfersOpenInAll + self.transfersArriving.count
    }

    mutating func forgetArrivals(now: ContinuousClock.Instant) {
      self.transfersArriving.removeAll { now - $0.at >= self.limits.arrivingFor }
    }
  }

  private let state: OSAllocatedUnfairLock<State>

  init(limits: Limits) {
    self.state = OSAllocatedUnfairLock(initialState: State(limits: limits))
  }

  func update(_ limits: Limits) {
    self.state.withLock { $0.limits = limits }
  }

  /// Connections from this Mac that can come in beyond `openInAll`.
  static let headroomForThisMac = 8
  /// How many times one address's limits an IPv6 /48 gets.
  static let networkShare = 4

  /// Whether to take a connection arriving from `address`, noting it if so.
  func admits(_ address: String, now: ContinuousClock.Instant = .now) -> Bool {
    self.refusal(for: address, now: now) == nil
  }

  /// Why a connection arriving from `address` isn't taken, or nil if it is, which it's noted as.
  func refusal(for address: String, now: ContinuousClock.Instant = .now) -> HotlineServerActivity.Reason? {
    if let refusal = self.outsideRefusal(for: address) {
      return refusal
    }
    let isLoopback = Self.isLoopback(address)
    let counted = Self.counted(address)
    return self.state.withLock { state in
      state.recent.removeAll { now - $0 >= .seconds(1) }
      let headroom = isLoopback ? Self.headroomForThisMac : 0
      guard state.openInAll < state.limits.openInAll.addingSaturated(headroom) else {
        return .full
      }
      guard state.recent.count < state.limits.newPerSecond.addingSaturated(headroom) else {
        return .busy
      }
      if !isLoopback {
        // Every group it counts in has to have room, before it's noted in any.
        var attempts: [[ContinuousClock.Instant]] = []
        for (key, share) in counted {
          let recent = (state.attempts[key] ?? []).filter { now - $0 < .seconds(60) }
          state.attempts[key] = recent.isEmpty ? nil : recent
          guard state.open[key, default: 0] < state.limits.openPerAddress.multipliedSaturated(by: share) else {
            return .tooMany
          }
          guard recent.count < state.limits.newPerMinutePerAddress.multipliedSaturated(by: share) else {
            return .tooOften
          }
          attempts.append(recent)
        }
        for ((key, _), recent) in zip(counted, attempts) {
          state.attempts[key] = recent + [now]
        }
      }
      state.recent.append(now)
      return nil
    }
  }

  /// Why a connection from `address` isn't taken while only this Mac and the networks it's on
  /// can connect, or nil. Checked before anything else, and counted in nothing, as it costs
  /// least to turn away.
  private func outsideRefusal(for address: String) -> HotlineServerActivity.Reason? {
    guard self.state.withLock({ $0.limits.onlyThisNetwork }), !Self.isOnThisNetwork(address) else {
      return nil
    }
    return .outsideNetwork
  }

  /// Notes a connection that's been taken is open, until `closed`.
  func opened(_ address: String) {
    let counted = Self.counted(address)
    self.state.withLock { state in
      for (key, _) in counted {
        state.open[key, default: 0] += 1
      }
      state.openInAll += 1
    }
  }

  func closed(_ address: String) {
    let counted = Self.counted(address)
    self.state.withLock { state in
      for (key, _) in counted {
        let open = state.open[key, default: 0] - 1
        state.open[key] = open > 0 ? open : nil
      }
      state.openInAll = max(0, state.openInAll - 1)
    }
  }

  /// Forgets what's open, for a server starting again, when nothing is.
  func reset() {
    self.state.withLock { state in
      state.open.removeAll()
      state.openInAll = 0
      state.transfersOpen.removeAll()
      state.transfersOpenInAll = 0
      state.offered.removeAll()
      state.offeredInAll = 0
      state.transfersArriving.removeAll()
      state.recentTransfers.removeAll()
      state.transferAttempts.removeAll()
      state.failedClaims.removeAll()
    }
  }

  // MARK: - Transfers

  /// Transfer connections one address can have beyond the transfers it's been offered, as for a
  /// client connecting again for one it's just had. Several times as many for an IPv6 /48.
  static let spareTransfers = 2
  /// The same, for everyone together.
  static let spareTransfersInAll = 16

  /// Notes that `address` has been offered a transfer, which it can connect for, until `unexpect`.
  func expect(_ address: String) {
    let counted = Self.counted(address)
    self.state.withLock { state in
      for (key, _) in counted {
        state.offered[key, default: 0] += 1
      }
      state.offeredInAll += 1
    }
  }

  func unexpect(_ address: String) {
    let counted = Self.counted(address)
    self.state.withLock { state in
      for (key, _) in counted {
        let left = state.offered[key, default: 0] - 1
        state.offered[key] = left > 0 ? left : nil
      }
      state.offeredInAll = max(0, state.offeredInAll - 1)
    }
  }

  /// Transfer connections that can name nothing offered to them in a minute, from one address,
  /// as when guessing references, before more from there are turned away.
  static let maxFailedClaims = 8

  /// Why a connection arriving at the transfer port from `address` isn't taken, or nil if it is,
  /// which counts it as on its way until it's handed over. Nothing but transfers comes there, so an
  /// address can have as many connections as it's been offered transfers, however quickly they
  /// come, as someone downloading a lot connects for each. Beyond those, a couple more, as any
  /// address can, at no more than people connecting can, in a budget of their own. An address
  /// that's named nothing offered to it a few times in a minute is turned away for a while.
  func transferRefusal(for address: String, now: ContinuousClock.Instant = .now) -> HotlineServerActivity.Reason? {
    if let refusal = self.outsideRefusal(for: address) {
      return refusal
    }
    let isLoopback = Self.isLoopback(address)
    let counted = Self.counted(address)
    return self.state.withLock { state in
      state.forgetArrivals(now: now)
      if !isLoopback {
        for (key, share) in counted {
          let failed = (state.failedClaims[key] ?? []).filter { now - $0 < .seconds(60) }
          state.failedClaims[key] = failed.isEmpty ? nil : failed
          guard failed.count < Self.maxFailedClaims.multipliedSaturated(by: share) else {
            return .tooOften
          }
        }
      }
      let isOffered = state.transfersInAll < state.offeredInAll && (isLoopback || counted.allSatisfy { key, _ in
        state.transfers(in: key) < state.offered[key, default: 0]
      })
      if !isOffered {
        let headroom = isLoopback ? Self.headroomForThisMac : 0
        guard state.transfersInAll < state.offeredInAll.addingSaturated(Self.spareTransfersInAll + headroom) else {
          return .full
        }
        state.recentTransfers.removeAll { now - $0 >= .seconds(1) }
        guard state.recentTransfers.count < state.limits.newPerSecond.addingSaturated(headroom) else {
          return .busy
        }
        if !isLoopback {
          var attempts: [[ContinuousClock.Instant]] = []
          for (key, share) in counted {
            guard state.transfers(in: key) < state.offered[key, default: 0].addingSaturated(Self.spareTransfers * share) else {
              return .tooMany
            }
            let recent = (state.transferAttempts[key] ?? []).filter { now - $0 < .seconds(60) }
            state.transferAttempts[key] = recent.isEmpty ? nil : recent
            guard recent.count < state.limits.newPerMinutePerAddress.multipliedSaturated(by: share) else {
              return .tooOften
            }
            attempts.append(recent)
          }
          for ((key, _), recent) in zip(counted, attempts) {
            state.transferAttempts[key] = recent + [now]
          }
        }
        state.recentTransfers.append(now)
      }
      state.transfersArriving.append((counted.map(\.key), now))
      return nil
    }
  }

  /// A transfer connection that was let in, ready now, and handed over: it counts as open, rather
  /// than on its way, until `closedTransfer`.
  func handedOver(_ address: String) {
    let keys = Self.counted(address).map(\.key)
    self.state.withLock { state in
      if let index = state.transfersArriving.firstIndex(where: { $0.keys == keys }) {
        state.transfersArriving.remove(at: index)
      }
      for key in keys {
        state.transfersOpen[key, default: 0] += 1
      }
      state.transfersOpenInAll += 1
    }
  }

  func closedTransfer(_ address: String) {
    let counted = Self.counted(address)
    self.state.withLock { state in
      for (key, _) in counted {
        let open = state.transfersOpen[key, default: 0] - 1
        state.transfersOpen[key] = open > 0 ? open : nil
      }
      state.transfersOpenInAll = max(0, state.transfersOpenInAll - 1)
    }
  }

  /// Notes a transfer connection from `address` that named nothing offered to it.
  func claimFailed(_ address: String, now: ContinuousClock.Instant = .now) {
    guard !Self.isLoopback(address) else {
      return
    }
    let counted = Self.counted(address)
    self.state.withLock { state in
      for (key, _) in counted {
        state.failedClaims[key, default: []].append(now)
      }
    }
  }

  /// Whether two addresses are one machine's, as far as its transfers go: the same, or, for IPv6
  /// addresses elsewhere, in the same /64, as a Mac's temporary address changes while it's
  /// connected, and a transfer it starts after that comes from its new one.
  static func isSameMachine(_ first: String, _ second: String) -> Bool {
    guard first != second else {
      return true
    }
    guard first.contains(":"), second.contains(":"), let a = IPv6Address(first), let b = IPv6Address(second),
          !Self.isNearby(a), !Self.isNearby(b) else {
      return false
    }
    return a.rawValue.prefix(8) == b.rawValue.prefix(8)
  }

  /// What an address counts in, with how many times one address's limits each gets: its group,
  /// and for IPv6, its /48.
  static func counted(_ address: String) -> [(key: String, share: Int)] {
    var counted = [(key: self.group(of: address), share: 1)]
    if let network = self.network(of: address) {
      counted.append((key: network, share: self.networkShare))
    } else if let neighborhood = self.neighborhood(of: address) {
      counted.append((key: neighborhood, share: self.neighborhoodShare))
    }
    return counted
  }

  /// How many times one address's limits a network this Mac's on gets, all together.
  static let neighborhoodShare = 8

  /// For an IPv6 address on a network this Mac's on, which counts as itself, the /64 it's in,
  /// where anyone can take as many new addresses as they like, as all link-local ones are one.
  static func neighborhood(of address: String) -> String? {
    guard address.contains(":"), let ipv6 = IPv6Address(address), Self.isNearby(ipv6) else {
      return nil
    }
    let bytes = [UInt8](ipv6.rawValue.prefix(8))
    let groups = stride(from: 0, to: 8, by: 2).map { String(format: "%x", UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1])) }
    return "nearby " + groups.joined(separator: ":") + "::/64"
  }

  /// Forgets attempts too old to count, now and then, so addresses seen once don't stay.
  func prune(now: ContinuousClock.Instant = .now) {
    self.state.withLock { state in
      func recent(_ times: [ContinuousClock.Instant]) -> [ContinuousClock.Instant]? {
        let recent = times.filter { now - $0 < .seconds(60) }
        return recent.isEmpty ? nil : recent
      }
      state.attempts = state.attempts.compactMapValues(recent)
      state.transferAttempts = state.transferAttempts.compactMapValues(recent)
      state.failedClaims = state.failedClaims.compactMapValues(recent)
      state.forgetArrivals(now: now)
    }
  }

  // MARK: - Addresses

  /// What an address counts as, for limits and bans: itself for IPv4, its /64 network for IPv6.
  /// An address on a network this Mac's on counts as itself too, as one network's people all
  /// share its /64: a link-local or unique local address, or one in a /64 this Mac has.
  static func group(of address: String) -> String {
    guard address.contains(":"), let ipv6 = IPv6Address(address) else {
      return address
    }
    if Self.isNearby(ipv6) {
      return address
    }
    let bytes = [UInt8](ipv6.rawValue.prefix(8))
    let groups = stride(from: 0, to: 8, by: 2).map { String(format: "%x", UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1])) }
    return groups.joined(separator: ":") + "::/64"
  }

  /// An IPv6 address's wider network, its /48, or nil for IPv4, or for an address nearby.
  static func network(of address: String) -> String? {
    guard address.contains(":"), let ipv6 = IPv6Address(address), !Self.isNearby(ipv6) else {
      return nil
    }
    let bytes = [UInt8](ipv6.rawValue.prefix(6))
    let groups = stride(from: 0, to: 6, by: 2).map { String(format: "%x", UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1])) }
    return groups.joined(separator: ":") + "::/48"
  }

  static func isLoopback(_ address: String) -> Bool {
    address == "::1" || address.hasPrefix("127.")
  }

  /// Whether `address` is this Mac or on a network it's on, which is everyone who can connect
  /// while the internet isn't let in:
  /// - this Mac
  /// - private addresses: 10/8, 172.16/12, 192.168/16, and IPv6's unique local fc00::/7
  /// - link-local addresses: 169.254/16 and fe80::/10
  /// - 100.64/10, which VPNs like Tailscale give out, and which the internet can't reach
  /// - any address on one of the networks this Mac's on, as at a university or office, where
  ///   everyone has a public address, and an IPv6 address in one of this Mac's /64s
  static func isOnThisNetwork(_ address: String) -> Bool {
    if Self.isLoopback(address) {
      return true
    }
    if address.contains(":") {
      guard let ipv6 = IPv6Address(address) else {
        return false
      }
      if ipv6.isIPv4Mapped, let ipv4 = ipv6.asIPv4 {
        return Self.isOnThisNetwork(ipv4)
      }
      return Self.isNearby(ipv6)
    }
    return IPv4Address(address).map(Self.isOnThisNetwork) ?? false
  }

  private static func isOnThisNetwork(_ address: IPv4Address) -> Bool {
    let bytes = [UInt8](address.rawValue)
    guard bytes.count == 4 else {
      return false
    }
    switch (bytes[0], bytes[1]) {
    case (127, _), (10, _), (192, 168), (169, 254):
      return true
    case (172, let second) where second & 0xF0 == 16:
      return true
    case (100, let second) where second & 0xC0 == 64:
      return true
    default:
      let value = bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
      return Self.own().networks.contains { value & $0.mask == $0.address & $0.mask }
    }
  }

  /// Whether an IPv6 address is on a network this Mac's on: link-local, fe80::/10, unique local,
  /// fc00::/7, or in one of the /64s this Mac has itself.
  static func isNearby(_ address: IPv6Address) -> Bool {
    let bytes = [UInt8](address.rawValue)
    if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 || bytes[0] & 0xFE == 0xFC {
      return true
    }
    return Self.own().prefixes.contains(Data(bytes.prefix(8)))
  }

  /// The networks this Mac's on, as its own addresses say: the IPv6 /64s it has, and the IPv4
  /// networks, with their masks.
  private struct Own: Sendable {
    struct Network: Sendable {
      let address: UInt32
      let mask: UInt32
    }

    var looked: ContinuousClock.Instant?
    var prefixes: Set<Data> = []
    var networks: [Network] = []
  }

  /// The networks this Mac's on, looked up at most once a minute.
  private static let owned = OSAllocatedUnfairLock(initialState: Own())

  private static func own() -> Own {
    let now = ContinuousClock.now
    return self.owned.withLock { cache in
      if let looked = cache.looked, now - looked < .seconds(60) {
        return cache
      }
      var found = Own(looked: now)
      var interfaces: UnsafeMutablePointer<ifaddrs>?
      if getifaddrs(&interfaces) == 0 {
        var next = interfaces
        while let interface = next {
          if let address = interface.pointee.ifa_addr {
            switch Int32(address.pointee.sa_family) {
            case AF_INET6:
              address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { ipv6 in
                var raw = ipv6.pointee.sin6_addr
                found.prefixes.insert(withUnsafeBytes(of: &raw) { Data($0.prefix(8)) })
              }
            case AF_INET:
              if let netmask = interface.pointee.ifa_netmask {
                let own = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                // Never a mask so wide it takes in much of the internet, as a VPN's can be.
                if mask.leadingZeroBitCount == 0, mask.nonzeroBitCount >= 8 {
                  found.networks.append(Own.Network(address: own, mask: mask))
                }
              }
            default:
              break
            }
          }
          next = interface.pointee.ifa_next
        }
        freeifaddrs(interfaces)
      }
      cache = found
      return found
    }
  }
}

extension Int {
  /// The sum, or the most an Int can be, rather than a crash, for limits set very high.
  func addingSaturated(_ other: Int) -> Int {
    let (sum, overflow) = self.addingReportingOverflow(other)
    return overflow ? (other > 0 ? .max : .min) : sum
  }

  func multipliedSaturated(by other: Int) -> Int {
    let (product, overflow) = self.multipliedReportingOverflow(by: other)
    return overflow ? ((self < 0) != (other < 0) ? .min : .max) : product
  }
}

/// How much of something someone can do, as a bucket that holds up to a burst and fills again at a
/// steady rate: what they don't use builds up, to the burst, and doing more than that has to wait
/// for it to fill.
struct HotlineServerAllowance: Sendable {
  private var available: Double
  private var asOf: ContinuousClock.Instant

  /// Full, to `burst`.
  init(burst: Int, now: ContinuousClock.Instant = .now) {
    self.available = Double(burst)
    self.asOf = now
  }

  /// Takes `cost` if that much is there, after filling it for the time since it was last used.
  mutating func take(_ cost: Double = 1, burst: Int, perSecond: Double, now: ContinuousClock.Instant = .now) -> Bool {
    self.fill(burst: burst, perSecond: perSecond, now: now)
    guard self.available >= cost else {
      return false
    }
    self.available -= cost
    return true
  }

  /// Takes `cost` whether it's there or not, and gives back how long to wait for it to have been,
  /// which is zero when it was, or nil when it never fills again.
  mutating func reserve(_ cost: Double = 1, burst: Int, perSecond: Double, now: ContinuousClock.Instant = .now) -> Duration? {
    self.fill(burst: burst, perSecond: perSecond, now: now)
    self.available -= cost
    guard self.available < 0 else {
      return .zero
    }
    return Self.duration(-self.available, perSecond: perSecond)
  }

  /// How long until `cost` is there, or nil when it never will be.
  func wait(for cost: Double, perSecond: Double, now: ContinuousClock.Instant = .now) -> Duration? {
    let elapsed = now - self.asOf
    let available = self.available + max(0, Self.seconds(elapsed)) * perSecond
    guard available < cost else {
      return .zero
    }
    return Self.duration((cost - available), perSecond: perSecond)
  }

  /// The longest anyone's made to wait, however slowly it fills.
  static let longestWait: Duration = .seconds(3600)

  /// How long it takes to fill by `amount`, at most `longestWait`, or nil for never.
  private static func duration(_ amount: Double, perSecond: Double) -> Duration? {
    guard perSecond > 0, perSecond.isFinite else {
      return nil
    }
    let seconds = amount / perSecond
    return seconds.isFinite && seconds < 3600 ? .seconds(seconds) : Self.longestWait
  }

  private mutating func fill(burst: Int, perSecond: Double, now: ContinuousClock.Instant) {
    let elapsed = now - self.asOf
    self.available = min(Double(burst), self.available + max(0, Self.seconds(elapsed)) * perSecond)
    self.asOf = now
  }

  private static func seconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
  }
}
#endif
