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
    }
  }

  /// What an address counts in, with how many times one address's limits each gets: its group,
  /// and for IPv6, its /48.
  static func counted(_ address: String) -> [(key: String, share: Int)] {
    var counted = [(key: self.group(of: address), share: 1)]
    if let network = self.network(of: address) {
      counted.append((key: network, share: self.networkShare))
    }
    return counted
  }

  /// Forgets attempts too old to count, now and then, so addresses seen once don't stay.
  func prune(now: ContinuousClock.Instant = .now) {
    self.state.withLock { state in
      state.attempts = state.attempts.compactMapValues { times in
        let recent = times.filter { now - $0 < .seconds(60) }
        return recent.isEmpty ? nil : recent
      }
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

  /// Whether an IPv6 address is on a network this Mac's on: link-local, fe80::/10, unique local,
  /// fc00::/7, or in one of the /64s this Mac has itself.
  static func isNearby(_ address: IPv6Address) -> Bool {
    let bytes = [UInt8](address.rawValue)
    if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 || bytes[0] & 0xFE == 0xFC {
      return true
    }
    return Self.ownPrefixes().contains(Data(bytes.prefix(8)))
  }

  /// The IPv6 /64s this Mac has, looked up at most once a minute.
  private static let prefixes = OSAllocatedUnfairLock<(looked: ContinuousClock.Instant?, prefixes: Set<Data>)>(initialState: (nil, []))

  private static func ownPrefixes() -> Set<Data> {
    let now = ContinuousClock.now
    return self.prefixes.withLock { cache in
      if let looked = cache.looked, now - looked < .seconds(60) {
        return cache.prefixes
      }
      var found = Set<Data>()
      var interfaces: UnsafeMutablePointer<ifaddrs>?
      if getifaddrs(&interfaces) == 0 {
        var next = interfaces
        while let interface = next {
          if let address = interface.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET6) {
            address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { ipv6 in
              var raw = ipv6.pointee.sin6_addr
              found.insert(withUnsafeBytes(of: &raw) { Data($0.prefix(8)) })
            }
          }
          next = interface.pointee.ifa_next
        }
        freeifaddrs(interfaces)
      }
      cache = (now, found)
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
