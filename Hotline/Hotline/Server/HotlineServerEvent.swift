#if os(macOS)
import Foundation

/// What's happening on a server, for whatever shows it.
public enum HotlineServerEvent: Sendable {
  /// It started, or changed how it listens.
  case started(HotlineServerStatus)
  /// It stopped.
  case stopped
  /// It stopped by itself, as when it couldn't go on listening, saying why. `stopped` follows.
  case failed(String)
  /// Someone finished logging in.
  case personJoined(HotlineServerPerson)
  /// Someone changed their name, icon or status.
  case personChanged(HotlineServerPerson)
  /// Someone left.
  case personLeft(id: UInt16)
  /// An account was made, changed or deleted.
  case accountsChanged
  /// Someone, or some addresses, were banned, or let back in.
  case bansChanged
  /// It was listed on a tracker, or couldn't be.
  case trackerUpdated(id: UUID, result: HotlineServerTrackerResult)
  /// What's happened was written to its activity, which shows it there now.
  case activityRecorded
}

/// Where a server is listening.
public struct HotlineServerStatus: Sendable, Equatable {
  public var isRunning: Bool = false
  /// The port for connections without encryption, if it's listening on one.
  public var port: UInt16?
  /// The port for encrypted connections, if it's listening on one.
  public var encryptedPort: UInt16?
  /// Whether the plain port only turns people away, as encrypted-only servers do.
  public var refusesUnencrypted: Bool = false

  public init() {}
}

/// Someone connected to a server.
public struct HotlineServerPerson: Sendable, Equatable, Identifiable {
  public let id: UInt16
  /// Who they are in the server's activity.
  public var visitor: HotlineServerVisitor.ID
  public var name: String
  public var iconID: UInt16
  /// The account they logged in with, or nil for a guest.
  public var login: String?
  /// The address they connected from.
  public var address: String
  public var isEncrypted: Bool
  /// The version their Hotline app gave, like 190 for 1.9.
  public var clientVersion: Int
  public var connectedAt: Date
  public var isIdle: Bool
  public var isAdmin: Bool

  /// Whether they can be banned, or only disconnected, as anyone connected from this Mac is.
  public var canBeBanned: Bool {
    !HotlineServerGate.isLoopback(self.address)
  }
}
#endif
