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

    self.queue.sync {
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
    let requests = self.requests.withLock { requests in
      defer { requests.removeAll() }
      return requests
    }
    guard !requests.isEmpty else {
      return
    }
    // Ended on the queue the system answers on, as it has to be, and only then let go of what it
    // answered with.
    self.queue.sync {
      for request in requests {
        if let reference = request.reference {
          DNSServiceRefDeallocate(reference)
        }
        request.context.release()
      }
    }
    self.continuation.finish()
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
