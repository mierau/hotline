#if os(macOS)
import dnssd
import Foundation
import os

/// Asks the router this Mac's behind to open ports to it, so people on the internet can connect,
/// for as long as it's running, and says what came of it: the address the internet knows the
/// router by, and the ports it opened, or why it couldn't. The system does the asking, by PCP,
/// NAT-PMP or UPnP, whichever the router takes, renews what's opened, and closes it again when
/// it's stopped. On a Mac with an address of its own on the internet, nothing needs opening, and
/// it says so with that address.
public final class HotlineServerPortMapper: Sendable {
  public enum State: Sendable, Equatable {
    /// Still asking, or waiting for the network.
    case opening
    /// Open: the address people on the internet reach it at, and each port as they reach it,
    /// which is usually the same port.
    case open(address: String, ports: [UInt16: UInt16])
    case failed(Failure)
  }

  public enum Failure: Sendable, Equatable {
    /// The router doesn't open ports when it's asked, or it's been set not to.
    case unsupported
    /// The router's behind another one, as when a provider's modem is a router too, which
    /// would have to let people through as well.
    case doubleNAT
    /// The router's address is one the internet provider shares among its customers, which no
    /// one outside can reach, whatever the router does.
    case sharedAddress(String)
    /// The router opened other ports than the ones asked for, without each port's next one
    /// beside it, which Hotline apps use for file transfers.
    case portsMoved
    /// The router hasn't answered at all, in `answerTime`, as one that doesn't open ports often
    /// doesn't. It's still listened for, and is open if it does answer.
    case noAnswer
    /// Something else, with the system's error.
    case other(Int32)
  }

  /// What came of it, as it changes, starting with `opening`.
  public let states: AsyncStream<State>
  private let continuation: AsyncStream<State>.Continuation
  /// Where the system's answers come, and its requests are ended.
  private let queue = DispatchQueue(label: "Hotline Server Port Mapper", qos: .utility)
  private let ports: [UInt16]
  private let requests = OSAllocatedUnfairLock<[Request]>(initialState: [])
  private let replies = OSAllocatedUnfairLock<(byPort: [UInt16: Reply], last: State?, timedOut: Bool)>(initialState: ([:], nil, false))

  /// How long the router has to answer before it's said not to have.
  static let answerTime: TimeInterval = 30

  /// What the system said about one port.
  struct Reply: Sendable, Equatable {
    var error: Int32
    /// The router's address on the internet, in host byte order, or 0 when it isn't known.
    var address: UInt32
    var externalPort: UInt16
  }

  /// One port being asked for, with what's handed to the system to answer with.
  private struct Request: @unchecked Sendable {
    let reference: DNSServiceRef?
    let context: Unmanaged<Context>
  }

  /// What the system's answer for a port is passed back with.
  private final class Context: Sendable {
    let port: UInt16
    let received: @Sendable (UInt16, Reply) -> Void

    init(port: UInt16, received: @escaping @Sendable (UInt16, Reply) -> Void) {
      self.port = port
      self.received = received
    }
  }

  /// Starts asking for `ports`, TCP, each to be reached from outside on the same port.
  public init(ports: [UInt16]) {
    self.ports = Array(Set(ports)).sorted()
    (self.states, self.continuation) = AsyncStream.makeStream(of: State.self, bufferingPolicy: .bufferingNewest(8))
    self.continuation.yield(.opening)

    let replies = self.replies
    let continuation = self.continuation
    let asked = self.ports
    let received: @Sendable (UInt16, Reply) -> Void = { port, reply in
      let state = replies.withLock { replies -> State? in
        replies.byPort[port] = reply
        let state = Self.state(of: replies.byPort, asked: asked, timedOut: replies.timedOut)
        guard state != replies.last else {
          return nil
        }
        replies.last = state
        return state
      }
      if let state {
        continuation.yield(state)
      }
    }

    // Asked on the queue the system answers on, without waiting for it, as the system's Bonjour
    // service can be slow to take it, and this is started from the main thread.
    self.queue.async {
      var requests: [Request] = []
      for port in self.ports {
        let context = Unmanaged.passRetained(Context(port: port, received: received))
        var reference: DNSServiceRef?
        let error = DNSServiceNATPortMappingCreate(
          &reference, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_TCP), port.bigEndian, port.bigEndian, 0,
          Self.answered, context.toOpaque()
        )
        if error == DNSServiceErrorType(kDNSServiceErr_NoError), let reference {
          DNSServiceSetDispatchQueue(reference, self.queue)
          requests.append(Request(reference: reference, context: context))
        } else {
          requests.append(Request(reference: nil, context: context))
          received(port, Reply(error: error, address: 0, externalPort: 0))
        }
      }
      self.requests.withLock { [requests] in $0 = requests }
    }

    // A router that never answers is said not to have, after a while.
    self.queue.asyncAfter(deadline: .now() + Self.answerTime) {
      let state = replies.withLock { replies -> State? in
        replies.timedOut = true
        let state = Self.state(of: replies.byPort, asked: asked, timedOut: true)
        guard state != replies.last else {
          return nil
        }
        replies.last = state
        return state
      }
      if let state {
        continuation.yield(state)
      }
    }
  }

  deinit {
    self.stop()
  }

  /// Stops asking, which has the router close what it opened.
  public func stop() {
    // Ended on the queue the system answers on, as it has to be, after asking that's still to
    // start there, and without waiting for it, as this is stopped from the main thread. Only then
    // is what it answered with let go of.
    let requests = self.requests
    self.queue.async {
      let ended = requests.withLock { requests in
        defer { requests.removeAll() }
        return requests
      }
      for request in ended {
        if let reference = request.reference {
          DNSServiceRefDeallocate(reference)
        }
        request.context.release()
      }
    }
    self.continuation.finish()
  }

  // MARK: - Asking for the Address Alone

  /// What the router says when it's asked only for its address on the internet.
  public enum Address: Sendable, Equatable {
    /// People on the internet would reach this Mac at this address, once its ports are open.
    case reachable(String)
    /// They couldn't, or the router couldn't say, for the reasons opening the ports fails.
    case unreachable(Failure)
  }

  /// Asks the router this Mac's behind for its address on the internet, which opens nothing, as
  /// Settings shows it before the server's on, waiting up to `time` for it to answer. The system
  /// asks it as it does for ports, by PCP, NAT-PMP or UPnP.
  public static func askAddress(within time: TimeInterval = 10) async -> Address {
    await withCheckedContinuation { (continuation: CheckedContinuation<Address, Never>) in
      let queue = DispatchQueue(label: "Hotline Server Router Address", qos: .utility)
      let asking = Asking(continuation)
      let context = Unmanaged.passRetained(Context(port: 0) { _, reply in
        if let address = Self.address(from: Self.state(of: [0: reply], asked: [0])) {
          asking.finish(address, on: queue)
        }
      })
      // Nothing for a protocol, the ports or how long they're kept asks for the address alone.
      var reference: DNSServiceRef?
      let error = DNSServiceNATPortMappingCreate(&reference, 0, 0, 0, 0, 0, 0, Self.answered, context.toOpaque())
      guard error == DNSServiceErrorType(kDNSServiceErr_NoError), let reference else {
        context.release()
        let failed = Self.state(of: [0: Reply(error: error, address: 0, externalPort: 0)], asked: [0])
        continuation.resume(returning: Self.address(from: failed) ?? .unreachable(.other(error)))
        return
      }
      asking.request = Request(reference: reference, context: context)
      DNSServiceSetDispatchQueue(reference, queue)
      queue.asyncAfter(deadline: .now() + time) {
        asking.finish(.unreachable(.noAnswer), on: queue)
      }
    }
  }

  /// What a state says of the router's address, as asking for it alone takes it, or nil while
  /// there's no answer yet, as while the network comes up.
  static func address(from state: State) -> Address? {
    switch state {
    case .opening:
      nil
    case .open(let address, _):
      .reachable(address)
    case .failed(let failure):
      .unreachable(failure)
    }
  }

  /// Asking the router for its address: who's waiting for it, and what to end once it's said.
  /// It's only used on the queue the system answers on, but for its request, which is set
  /// before the system can answer.
  private final class Asking: @unchecked Sendable {
    private var continuation: CheckedContinuation<Address, Never>?
    var request: Request?

    init(_ continuation: CheckedContinuation<Address, Never>) {
      self.continuation = continuation
    }

    /// Says what came of it, the first time, and stops asking.
    func finish(_ address: Address, on queue: DispatchQueue) {
      guard let continuation = self.continuation else {
        return
      }
      self.continuation = nil
      continuation.resume(returning: address)
      guard let request = self.request else {
        return
      }
      self.request = nil
      // Ended just after the system's call that said it, rather than in it, on the same queue,
      // and only then is what it answered with let go of.
      queue.async {
        if let reference = request.reference {
          DNSServiceRefDeallocate(reference)
        }
        request.context.release()
      }
    }
  }

  /// What the system calls with what came of a port.
  private static let answered: DNSServiceNATPortMappingReply = { _, _, _, error, address, _, _, externalPort, _, context in
    guard let context else {
      return
    }
    let mapping = Unmanaged<Context>.fromOpaque(context).takeUnretainedValue()
    mapping.received(mapping.port, Reply(error: error, address: UInt32(bigEndian: address), externalPort: UInt16(bigEndian: externalPort)))
  }

  // MARK: - What Came of It

  /// What the answers so far add up to, for the ports asked for: open, once each is, at one
  /// address, each port with its next one beside it, or why not, which is that the router hasn't
  /// answered, once it's `timedOut` and it still hasn't.
  static func state(of replies: [UInt16: Reply], asked: [UInt16], timedOut: Bool = false) -> State {
    // Any one port that failed is why, and the router being behind another is the likeliest.
    let errors = asked.compactMap { replies[$0]?.error }.filter { $0 != DNSServiceErrorType(kDNSServiceErr_NoError) }
    if errors.contains(DNSServiceErrorType(kDNSServiceErr_DoubleNAT)) {
      return .failed(.doubleNAT)
    }
    if let error = errors.first {
      switch Int(error) {
      case kDNSServiceErr_NATPortMappingUnsupported, kDNSServiceErr_NATPortMappingDisabled, kDNSServiceErr_NATTraversal:
        return .failed(.unsupported)
      default:
        return .failed(.other(error))
      }
    }
    let answered = asked.compactMap { replies[$0] }
    guard answered.count == asked.count, let address = answered.first(where: { $0.address != 0 })?.address else {
      // Not all of them yet, or no address yet, as while the network comes up.
      return timedOut ? .failed(.noAnswer) : .opening
    }
    let shown = Self.string(of: address)
    if Self.isShared(address) {
      return .failed(.sharedAddress(shown))
    }
    var ports: [UInt16: UInt16] = [:]
    for port in asked {
      ports[port] = replies[port]?.externalPort
    }
    // File transfers are on the port after each, so where both were asked for, they're still
    // side by side.
    for port in asked where port < .max && asked.contains(port + 1) {
      guard let outside = ports[port], let next = ports[port + 1], outside < .max, next == outside + 1 else {
        return .failed(.portsMoved)
      }
    }
    return .open(address: shown, ports: ports)
  }

  /// Whether an IPv4 address, in host byte order, is one no one on the internet can reach: one
  /// for a home or office network, or the range providers share among customers (100.64/10),
  /// or a link-local one.
  static func isShared(_ address: UInt32) -> Bool {
    let (a, b) = (address >> 24, (address >> 16) & 0xFF)
    return a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
      || (a == 100 && (64...127).contains(b)) || (a == 169 && b == 254)
  }

  static func string(of address: UInt32) -> String {
    "\(address >> 24).\((address >> 16) & 0xFF).\((address >> 8) & 0xFF).\(address & 0xFF)"
  }
}
#endif
