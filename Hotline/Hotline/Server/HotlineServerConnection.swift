#if os(macOS)
import Foundation
import Network
import NetSocket
import os

/// One client's connection to a server: it reads what the client sends, one transaction at a time,
/// and hands what the server sends it to the socket without waiting for it to go, so a client
/// that's slow to read never holds the server up. What any of it means is up to the server.
final class HotlineServerConnection: Sendable {
  /// Which port it came in on.
  enum Door: Sendable {
    /// The usual port, without encryption.
    case plain
    /// The encrypted port.
    case encrypted
    /// The usual port of a server that only takes encrypted connections, which turns everyone
    /// away at the handshake, before they can send a password.
    case refusing
  }

  enum Failure: Error {
    /// It didn't start the way a Hotline client does.
    case notHotline
    /// A transaction said it was bigger than a client ever needs to send.
    case tooLarge(Int)
    /// A transaction claimed to come in parts, which Hotline clients never send.
    case malformed
  }

  let id: Int
  let door: Door
  /// The address it came from, as in 192.168.1.20 or fe80::1, without a port.
  let address: String

  private let socket: NetSocket
  /// What's been handed to the socket and hasn't gone yet, which a client that's stopped reading
  /// lets pile up, and whether any more can be.
  private let outgoing = OSAllocatedUnfairLock(initialState: Outgoing())
  private let maxQueuedBytes: Int
  /// What counts the bytes it sends and takes in, for how busy the server's been.
  private let counter: HotlineServerCounter?

  init(id: Int, socket: NetSocket, address: String, door: Door, maxQueuedBytes: Int, counter: HotlineServerCounter? = nil) {
    self.id = id
    self.door = door
    self.socket = socket
    self.address = address
    self.maxQueuedBytes = maxQueuedBytes
    self.counter = counter
  }

  private struct Outgoing {
    /// Bytes handed to the socket that haven't gone yet.
    var queued = 0
    /// Once it's finishing or closed, nothing more goes.
    var isFinished = false
    /// Whoever's waiting for everything handed over to have gone, once it's finishing.
    var waiting: [CheckedContinuation<Void, Never>] = []

    /// Whoever's waiting, when it's finishing and nothing's left to go, who can stop waiting.
    mutating func done() -> [CheckedContinuation<Void, Never>] {
      guard self.isFinished, self.queued == 0 else {
        return []
      }
      defer {
        self.waiting = []
      }
      return self.waiting
    }
  }

  var isEncrypted: Bool {
    self.door == .encrypted
  }

  /// Whether it came from this Mac.
  var isLoopback: Bool {
    HotlineServerGate.isLoopback(self.address)
  }

  // MARK: - Reading

  /// Reads the client's greeting: "TRTPHOTL" and two numbers that say nothing useful.
  func readHandshake() async throws {
    let greeting = try await self.socket.read(12)
    guard greeting.prefix(8) == Data("TRTPHOTL".utf8) else {
      throw Failure.notHotline
    }
  }

  /// Reads the next transaction, refusing one that says it's bigger than `limit` before taking
  /// in any more of it.
  func readTransaction(limit: Int) async throws -> HotlineTransaction {
    let header = try await self.socket.peek(awaiting: HotlineTransaction.headerSize)
    guard let totalSize = header.read(UInt32.self, at: 12, endian: .big),
          let dataSize = header.read(UInt32.self, at: 16, endian: .big) else {
      throw Failure.malformed
    }
    guard Int(dataSize) <= limit else {
      throw Failure.tooLarge(Int(dataSize))
    }
    guard totalSize == dataSize else {
      throw Failure.malformed
    }
    // All of it in one read, rather than one for each part of its header, and one for the rest.
    let bytes = [UInt8](try await self.socket.read(HotlineTransaction.headerSize + Int(dataSize)))
    guard var transaction = HotlineTransaction(from: bytes) else {
      throw Failure.malformed
    }
    transaction.fields = HotlineTransaction.fields(in: Array(bytes[HotlineTransaction.headerSize...]))
    self.counter?.received(bytes.count)
    return transaction
  }

  // MARK: - Writing

  /// Answers the greeting: in, or turned away.
  func answerHandshake(accepted: Bool) {
    var reply = Data("TRTP".utf8)
    reply.append(UInt32(accepted ? 0 : 1), endian: .big)
    // The first thing sent, so there's always room for it.
    _ = self.enqueue(reply)
  }

  /// Queues a transaction to go out. False when it couldn't be, because the client has stopped
  /// reading and too much is waiting, or the connection's done.
  @discardableResult
  func send(_ transaction: HotlineTransaction) -> Bool {
    self.enqueue(Data(transaction.encoded()))
  }

  /// Hands bytes to the socket to go out, unless what's waiting already has reached
  /// `maxQueuedBytes`. So one reply bigger than that, like a long list of accounts, still goes,
  /// when it's the client's turn. Nothing waits for them to go, as sending to everyone on would
  /// otherwise wait on each of them in turn.
  private func enqueue(_ data: Data) -> Bool {
    let count = data.count
    let taken = self.outgoing.withLock { outgoing in
      guard !outgoing.isFinished, outgoing.queued < self.maxQueuedBytes else {
        return false
      }
      outgoing.queued += count
      return true
    }
    guard taken else {
      return false
    }
    let outgoing = self.outgoing
    self.socket.send(data) { _ in
      // Gone, or it can't go, as it's closed: either way, it isn't waiting any more.
      let done = outgoing.withLock { outgoing in
        outgoing.queued -= count
        return outgoing.done()
      }
      for waiter in done {
        waiter.resume()
      }
    }
    self.counter?.sent(count)
    return true
  }

  /// Lets nothing more go, and lets whoever's waiting for it to close stop, when nothing's left.
  private func stopTaking() {
    let done = self.outgoing.withLock { outgoing in
      outgoing.isFinished = true
      return outgoing.done()
    }
    for waiter in done {
      waiter.resume()
    }
  }

  /// Closes once everything queued has gone out, or after `deadline`, whichever's first, as a
  /// client that's stopped reading would otherwise keep it open for good.
  func finish(within deadline: Duration = .seconds(10)) {
    self.stopTaking()
    let socket = self.socket
    // What's been handed over goes first, and then the stream ends.
    HotlineServerWork.task {
      await socket.close()
    }
    HotlineServerWork.task {
      try? await Task.sleep(for: deadline)
      await socket.forceClose()
    }
  }

  /// Waits until it's closed, after `finish`, with everything queued gone out, or as much as
  /// could go.
  func closed() async {
    await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
      let isDone = self.outgoing.withLock { outgoing in
        guard !outgoing.isFinished || outgoing.queued > 0 else {
          return true
        }
        outgoing.waiting.append(waiter)
        return false
      }
      if isDone {
        waiter.resume()
      }
    }
  }

  /// Waits until every one of `connections` has closed, after `finish`, closing any still open at
  /// `deadline` at once, as a client that's stopped reading would otherwise hold it up.
  static func closed(_ connections: [HotlineServerConnection], within deadline: Duration) async {
    guard !connections.isEmpty else {
      return
    }
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        for connection in connections {
          await connection.closed()
        }
        return true
      }
      group.addTask {
        try? await Task.sleep(for: deadline)
        return false
      }
      // Whichever's first; at the deadline, what's left is closed, which ends its writing.
      if await group.next() == false {
        for connection in connections {
          await connection.close()
        }
      }
      group.cancelAll()
    }
  }

  /// Closes at once, without sending what's queued.
  func close() async {
    self.stopTaking()
    await self.socket.forceClose()
  }

  // MARK: -

  /// An endpoint's address, as people write them. IPv4 clients of a listener that takes both kinds
  /// can come as IPv6 addresses that wrap the IPv4 one, which is unwrapped.
  static func address(of endpoint: NWEndpoint) -> String {
    guard case .hostPort(let host, _) = endpoint else {
      return "\(endpoint)"
    }
    switch host {
    case .ipv4(let address):
      return "\(address)"
    case .ipv6(let address):
      // Only an IPv4 address in its IPv6 form, never one that merely ends in one, as "::127.0.0.1"
      // isn't this Mac.
      if address.isIPv4Mapped, let ipv4 = address.asIPv4 {
        return "\(ipv4)"
      }
      let text = "\(address)"
      return text.split(separator: "%", maxSplits: 1).first.map(String.init) ?? text
    case .name(let name, _):
      return name
    @unknown default:
      return "\(host)"
    }
  }
}
#endif
