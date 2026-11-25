#if os(macOS)
import Foundation
import NetSocket
import Network

/// Lists a server on trackers: a UDP packet to each, as soon as it starts, every five minutes, and
/// shortly after anything in its listing changes. Trackers drop servers they stop hearing from.
actor HotlineTrackerRegistrar {
  /// What trackers show for the server.
  struct Listing: Sendable, Equatable {
    var port: UInt16
    var users: UInt16
    /// Its encrypted port, which newer clients connect to, or 0 for none. Trackers pass it on in
    /// the two bytes after the user count, which used to be zero.
    var encryptedPort: UInt16
    var name: String
    var description: String
  }

  private let interval: Duration
  private let settleTime: Duration
  private let onResult: @Sendable (UUID, HotlineServerTrackerResult) -> Void
  /// A number the server picks once, which trackers can tell its listings apart by.
  private let passID = UInt32.random(in: 1...UInt32.max)
  /// Its own queue, which it runs on, and its connections too.
  nonisolated let queue = DispatchSerialQueue(label: "Hotline Server Trackers", qos: .utility)
  nonisolated var unownedExecutor: UnownedSerialExecutor {
    self.queue.asUnownedSerialExecutor()
  }

  private var trackers: [HotlineServerConfiguration.Tracker] = []
  private var listing: Listing?
  private var connections: [UUID: NWConnection] = [:]
  private var repeating: Task<Void, Never>?
  private var settling: Task<Void, Never>?

  init(interval: Duration = .seconds(300), settleTime: Duration = .seconds(10), onResult: @escaping @Sendable (UUID, HotlineServerTrackerResult) -> Void = { _, _ in }) {
    self.interval = interval
    self.settleTime = settleTime
    self.onResult = onResult
  }

  /// Lists the server on `trackers` now, and keeps it listed.
  func start(trackers: [HotlineServerConfiguration.Tracker], listing: Listing) {
    self.trackers = trackers
    self.listing = listing
    self.sendAll()
    self.repeating?.cancel()
    self.repeating = Task { [interval] in
      while !Task.isCancelled {
        try? await Task.sleep(for: interval)
        guard !Task.isCancelled else {
          return
        }
        self.sendAll()
      }
    }
  }

  /// Lists it on a new set of trackers, sending to them now, unless they're the ones it has.
  func update(trackers: [HotlineServerConfiguration.Tracker]) {
    guard trackers != self.trackers else {
      return
    }
    let removed = Set(self.trackers.map(\.id)).subtracting(trackers.map(\.id))
    for id in removed {
      self.connections.removeValue(forKey: id)?.cancel()
    }
    self.trackers = trackers
    if self.listing != nil {
      self.sendAll()
    }
  }

  /// Takes what's changed in the listing, and sends it once things have settled for a moment, so
  /// a crowd arriving at once is one update.
  func update(listing: Listing) {
    guard listing != self.listing, self.listing != nil else {
      return
    }
    self.listing = listing
    self.settling?.cancel()
    self.settling = Task { [settleTime] in
      try? await Task.sleep(for: settleTime)
      guard !Task.isCancelled else {
        return
      }
      self.sendAll()
    }
  }

  /// Stops listing it. Trackers drop it after a while without hearing from it.
  func stop() {
    self.repeating?.cancel()
    self.settling?.cancel()
    self.repeating = nil
    self.settling = nil
    self.listing = nil
    for connection in self.connections.values {
      connection.cancel()
    }
    self.connections.removeAll()
  }

  private static func isUsable(_ state: NWConnection.State) -> Bool {
    switch state {
    case .cancelled, .failed:
      false
    default:
      true
    }
  }

  private func sendAll() {
    guard let listing = self.listing else {
      return
    }
    for tracker in self.trackers {
      self.send(listing, to: tracker)
    }
  }

  private func send(_ listing: Listing, to tracker: HotlineServerConfiguration.Tracker) {
    let connection: NWConnection
    // One that's failed, as while this Mac was offline, sends nothing ever again, so it's made anew.
    if let existing = self.connections[tracker.id], Self.isUsable(existing.state) {
      connection = existing
    } else {
      self.connections[tracker.id]?.cancel()
      guard let port = NWEndpoint.Port(rawValue: tracker.port), !tracker.host.isEmpty else {
        self.onResult(tracker.id, .failed("That isn't a tracker's address."))
        return
      }
      connection = NWConnection(host: NWEndpoint.Host(tracker.host), port: port, using: .udp)
      let id = tracker.id
      let onResult = self.onResult
      connection.stateUpdateHandler = { state in
        if case .failed(let error) = state {
          onResult(id, .failed(error.localizedDescription))
        }
      }
      connection.start(queue: self.queue)
      self.connections[tracker.id] = connection
    }

    let id = tracker.id
    let onResult = self.onResult
    let packet = Self.packet(for: listing, passID: self.passID, password: tracker.password)
    connection.send(content: packet, completion: .contentProcessed { error in
      onResult(id, error.map { .failed($0.localizedDescription) } ?? .sent(.now))
    })
  }

  /// The packet a tracker takes a listing in, as Mobius sends it:
  ///
  ///     version 1 | port | users | encrypted port | pass ID | name | description | password
  ///
  /// with two-byte numbers, a four-byte pass ID, and each string a byte of length then its bytes.
  static func packet(for listing: Listing, passID: UInt32, password: String) -> Data {
    var packet = Data()
    packet.append(UInt16(1), endian: .big)
    packet.append(listing.port, endian: .big)
    packet.append(listing.users, endian: .big)
    packet.append(listing.encryptedPort, endian: .big)
    packet.append(passID, endian: .big)
    for text in [listing.name, listing.description, password] {
      let bytes = Self.trackerText(text)
      packet.append(UInt8(bytes.count))
      packet.append(contentsOf: bytes)
    }
    return packet
  }

  /// Text as trackers pass it on: Mac OS Roman, which every client reads, when it can be, or else
  /// UTF-8, which newer clients read, up to 255 bytes, cut at a whole character.
  static func trackerText(_ text: String) -> [UInt8] {
    let encoding: HotlineTextEncoding = text.canBeConverted(to: .macOSRoman) ? .macOSRoman : .utf8
    return encoding.bytes(text, limit: 255)
  }
}

/// How listing a server on a tracker last went.
public enum HotlineServerTrackerResult: Sendable, Equatable {
  /// Sent, as of then. Trackers don't answer, so that's all that's known.
  case sent(Date)
  case failed(String)
}
#endif
