#if os(macOS)
import Foundation
import os

/// How busy a server's been over a time: what happened, counted, never what was said, or by whom.
public struct HotlineServerStatistics: Sendable, Equatable {
  /// Visits that started.
  public var visits = 0
  /// Messages to the chat everyone's in, and private ones.
  public var chatMessages = 0
  public var privateMessages = 0
  /// Files downloaded and uploaded.
  public var downloads = 0
  public var uploads = 0
  /// Bytes sent and taken in, transfers and all.
  public var bytesSent: Int64 = 0
  public var bytesReceived: Int64 = 0

  public init(visits: Int = 0, chatMessages: Int = 0, privateMessages: Int = 0, downloads: Int = 0, uploads: Int = 0, bytesSent: Int64 = 0, bytesReceived: Int64 = 0) {
    self.visits = visits
    self.chatMessages = chatMessages
    self.privateMessages = privateMessages
    self.downloads = downloads
    self.uploads = uploads
    self.bytesSent = bytesSent
    self.bytesReceived = bytesReceived
  }

  /// Both together, as two hours are a longer time.
  public static func + (lhs: Self, rhs: Self) -> Self {
    Self(
      visits: lhs.visits &+ rhs.visits, chatMessages: lhs.chatMessages &+ rhs.chatMessages,
      privateMessages: lhs.privateMessages &+ rhs.privateMessages, downloads: lhs.downloads &+ rhs.downloads,
      uploads: lhs.uploads &+ rhs.uploads, bytesSent: lhs.bytesSent &+ rhs.bytesSent, bytesReceived: lhs.bytesReceived &+ rhs.bytesReceived
    )
  }

  var isEmpty: Bool {
    self == Self()
  }
}

/// What's going on with a server now: who's on, what's being transferred, and how fast it's
/// sending and taking in, over the last few seconds.
public struct HotlineServerLiveStatistics: Sendable, Equatable {
  public var people = 0
  public var transfers = 0
  /// In bytes a second.
  public var sending: Double = 0
  public var receiving: Double = 0

  public init(people: Int = 0, transfers: Int = 0, sending: Double = 0, receiving: Double = 0) {
    self.people = people
    self.transfers = transfers
    self.sending = sending
    self.receiving = receiving
  }
}

/// What a server counts as it happens, by the hour, waiting to be written with its activity, and
/// what it's sent and taken in, a second at a time, for how fast that's been lately. It's counted
/// under a lock, as each connection counts its own bytes.
final class HotlineServerCounter: Sendable {
  private struct State {
    /// What's been counted and not written, by the hour it was in.
    var waiting: [Int64: HotlineServerStatistics] = [:]
    /// Bytes sent and taken in, by the second, for the last few.
    var seconds: [(second: Int64, sent: Int, received: Int)] = []
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  /// How many seconds how fast it's been is worked out over.
  static let rateSeconds = 5

  /// The hour a time is in, as hours since 1970, which is how they're kept.
  static func hour(of date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 / 3_600).rounded(.down))
  }

  /// Counts something that happened.
  func count(_ what: WritableKeyPath<HotlineServerStatistics, Int>, by amount: Int = 1, at date: Date = .now) {
    let hour = Self.hour(of: date)
    self.state.withLock { state in
      state.waiting[hour, default: HotlineServerStatistics()][keyPath: what] &+= amount
    }
  }

  /// Counts bytes sent, or taken in.
  func sent(_ bytes: Int, at date: Date = .now) {
    self.add(sent: bytes, received: 0, at: date)
  }

  func received(_ bytes: Int, at date: Date = .now) {
    self.add(sent: 0, received: bytes, at: date)
  }

  private func add(sent: Int, received: Int, at date: Date) {
    let hour = Self.hour(of: date)
    let second = Int64(date.timeIntervalSince1970.rounded(.down))
    self.state.withLock { state in
      state.waiting[hour, default: HotlineServerStatistics()].bytesSent &+= Int64(sent)
      state.waiting[hour, default: HotlineServerStatistics()].bytesReceived &+= Int64(received)
      if let last = state.seconds.last, last.second == second {
        state.seconds[state.seconds.count - 1].sent &+= sent
        state.seconds[state.seconds.count - 1].received &+= received
      } else {
        state.seconds.append((second, sent, received))
        state.seconds.removeAll { second - $0.second > Int64(Self.rateSeconds) }
      }
    }
  }

  /// How fast it's sent and taken in, in bytes a second, over the last `rateSeconds` that have
  /// passed whole.
  func rates(at date: Date = .now) -> (sending: Double, receiving: Double) {
    let now = Int64(date.timeIntervalSince1970.rounded(.down))
    return self.state.withLock { state in
      let recent = state.seconds.filter { $0.second < now && now - $0.second <= Int64(Self.rateSeconds) }
      let seconds = Double(Self.rateSeconds)
      return (Double(recent.reduce(0) { $0 &+ $1.sent }) / seconds, Double(recent.reduce(0) { $0 &+ $1.received }) / seconds)
    }
  }

  /// What's waiting to be written, by the hour, which it isn't anymore.
  func take() -> [Int64: HotlineServerStatistics] {
    self.state.withLock { state in
      defer { state.waiting.removeAll() }
      return state.waiting
    }
  }

  /// What's still waiting, from `hour` on, to count with what's been written.
  func waiting(since hour: Int64) -> HotlineServerStatistics {
    self.waitingHours(since: hour).values.reduce(HotlineServerStatistics(), +)
  }

  /// The same, by the hour it was counted in.
  func waitingHours(since hour: Int64) -> [Int64: HotlineServerStatistics] {
    self.state.withLock { state in
      state.waiting.filter { $0.key >= hour }
    }
  }

  /// Puts back what couldn't be written, to try again.
  func putBack(_ hours: [Int64: HotlineServerStatistics]) {
    self.state.withLock { state in
      for (hour, counts) in hours {
        state.waiting[hour] = (state.waiting[hour] ?? HotlineServerStatistics()) + counts
      }
    }
  }
}
#endif
