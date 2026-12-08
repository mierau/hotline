#if os(macOS)
import Foundation

/// Something that happened on a server, kept so its host can look back on it: who came and went,
/// who was turned away and why, what admins did, and, only while the host records it, what was
/// said in the chat. What people say to each other privately is never kept, only how much of it
/// they sent.
///
/// What happens over and over, like a flood of connections from one place, is one entry with a
/// count, from when the first happened to when the last did.
public struct HotlineServerActivity: Sendable, Equatable, Identifiable {
  public enum Kind: String, Sendable, CaseIterable {
    /// The server started, or stopped.
    case started
    case stopped
    /// A visit, from when someone came in to when they left, or nil while they're on.
    case visit
    /// Connections from one place that were turned away, with why as `detail`, a `Reason`.
    case turnedAway
    /// Connections turned away while the server was full or busy, from everyone together, with
    /// why as `detail`.
    case busy
    /// Logins that failed, with the login tried as `detail`.
    case failedLogin
    /// Someone changed their name, to `name`, from `detail`.
    case renamed
    /// A line of chat, as `detail`, kept only while the host records the chat.
    case chat
    case emote
    /// Private messages someone sent, as a count, never what they said or to whom.
    case privateMessages
    /// Invitations to private chats someone sent, as a count.
    case invitations
    /// A message someone sent everyone, as `detail`.
    case broadcast
    /// Requests held back, and things refused, as someone sent more than the server takes.
    case slowedDown
    /// Someone was disconnected, by `actor`, or by the server, saying why as `detail`.
    case disconnected
    /// Someone was banned until the server stops, or, by the server, kept out for a while for
    /// flooding, as `detail` says; or banned for good, by `actor`; or let back in.
    case bannedForNow
    case bannedForGood
    case unbanned
    /// Someone, or a range of addresses, was banned for a while, by `actor`, for as many seconds
    /// as `detail` says, as a temporary ban is.
    case bannedForAWhile
    /// An account was made, changed or deleted, by `actor`, with its login as `detail`.
    case accountCreated
    case accountChanged
    case accountDeleted
    /// A download or upload, from when it was asked for to when it ended, as `transfer` says:
    /// what it was, how much of it went, and how it went.
    case downloaded
    case uploaded
    /// Downloads or uploads that were refused, of one thing for one reason, counted, as
    /// `refusedTransfer` says: which way, what was asked for, and what they were told.
    case transferRefused
    /// A post to the message board, as `detail`.
    case boardPost
    /// A post the host changed, by who posted it, and what it says now, in `detail`'s parts.
    case boardPostEdited
    /// A post the host hid from everyone, keeping it, or showed again, by who posted it, and what
    /// it says, in `detail`'s parts.
    case boardPostHidden
    case boardPostShown
    /// A post the host took off the board, by who posted it, and what it said, in `detail`'s parts,
    /// or every post, as many as `count`.
    case boardPostDeleted
    case boardCleared
    /// An article posted to the news, or deleted from it: its topic's path, and its title, in
    /// `detail`'s parts, and for a delete, "replies" when its replies went too.
    case articlePosted
    case articleDeleted
    /// A news category or topic made, or deleted with everything in it: its path, and "category"
    /// or "topic", in `detail`'s parts.
    case newsItemMade
    case newsItemDeleted
    /// A news category or topic the host renamed, or moved with everything in it: its path before,
    /// then its new name, or the path of where it went, empty for the top, then "category" or
    /// "topic", in `detail`'s parts.
    case newsItemRenamed
    case newsItemMoved
    /// Articles a topic's feed brought in, as many as `count`: the topic's path, and the feed's
    /// host, in `detail`'s parts.
    case newsFeedImported
    /// Something shared that someone moved to the Trash, renamed or moved, as its path, then for a
    /// rename or move the path it has now, in `detail`'s `parts`, or a folder they made.
    case fileDeleted
    case fileRenamed
    case fileMoved
    case folderMade
  }

  // MARK: - Transfers

  /// A download or upload, as its entry keeps it, in `detail`.
  public struct Transfer: Sendable, Equatable {
    /// Where it is in the shared folder.
    public var path: String
    /// How much of it went.
    public var done: Int64
    /// How much there is of it, as the client was told, or said.
    public var size: Int64
    public var status: Status
    public var isFolder: Bool
    /// Only a look at a file's data, as a client's Files window takes.
    public var isPreview: Bool

    public enum Status: String, Sendable {
      /// Asked for, and offered: waiting its turn, or for whoever asked to connect for it.
      case asked
      case going
      /// All of it went.
      case finished
      /// Its connection closed before it was done, as when whoever asked cancels it, or loses
      /// their connection, which look the same to the server.
      case stopped
      /// The server's host cancelled it, as the entry's `actor` says.
      case cancelled
      /// Whoever asked took it back before it went.
      case withdrawn
      /// Whoever asked left before it was done.
      case left
      /// Its turn came, and no one connected for it.
      case expired
      /// Nothing went for too long.
      case timedOut
      /// There was no more room on the disk for it.
      case noRoom
      /// It couldn't be done: the file changed as it went, or what came wasn't a file.
      case failed
      /// What's shared changed, or stopped being shared, or uploads were turned off.
      case unshared
      /// The server stopped.
      case serverStopped

      /// Whether it's still going on, asked for or going. One whose entry has ended anyway was
      /// going when the server stopped without saying how it ended, as when Hotline quit.
      public var isOngoing: Bool {
        self == .asked || self == .going
      }
    }

    public init(path: String, done: Int64 = 0, size: Int64, status: Status = .asked, isFolder: Bool = false, isPreview: Bool = false) {
      self.path = path
      self.done = done
      self.size = size
      self.status = status
      self.isFolder = isFolder
      self.isPreview = isPreview
    }

    /// Read from an entry's detail. One from before these were kept, a path and how much went,
    /// is one that finished.
    init?(detail: String?) {
      let parts = (detail ?? "").split(separator: HotlineServerActivity.separator, omittingEmptySubsequences: false).map(String.init)
      switch parts.count {
      case 2:
        let done = Int64(parts[1]) ?? 0
        self.init(path: parts[0], done: done, size: done, status: .finished)
      case 5...:
        let flags = parts[4].split(separator: ",")
        self.init(
          path: parts[0], done: Int64(parts[1]) ?? 0, size: Int64(parts[2]) ?? 0,
          status: Status(rawValue: parts[3]) ?? .stopped,
          isFolder: flags.contains("folder"), isPreview: flags.contains("preview")
        )
      default:
        return nil
      }
    }

    /// As an entry's detail, where the path has all the room the rest doesn't take.
    var detail: String {
      let flags = [self.isFolder ? "folder" : nil, self.isPreview ? "preview" : nil].compactMap { $0 }.joined(separator: ",")
      let rest = [String(self.done), String(self.size), self.status.rawValue, flags]
      let room = HotlineServerActivity.maxDetailBytes - rest.reduce(rest.count) { $0 + $1.utf8.count }
      let path = HotlineServerText.fitting(HotlineServerText.text(self.path, limit: room * 2), characters: room, bytes: room)
      return ([path] + rest).joined(separator: String(HotlineServerActivity.separator))
    }
  }

  /// The download or upload an entry's about.
  public var transfer: Transfer? {
    guard self.kind == .downloaded || self.kind == .uploaded else {
      return nil
    }
    return Transfer(detail: self.detail)
  }

  /// Changes the download or upload an entry's about.
  mutating func changeTransfer(_ change: (inout Transfer) -> Void) {
    guard var transfer = self.transfer else {
      return
    }
    change(&transfer)
    self.detail = transfer.detail
  }

  /// A download or upload that was refused, as its entry keeps it.
  public struct RefusedTransfer: Sendable, Equatable {
    public var isUpload: Bool
    /// What was asked for, as a path in the shared folder, as they wrote it.
    public var path: String
    public var isFolder: Bool
    /// What they were told.
    public var reason: String

    public init(isUpload: Bool, path: String, isFolder: Bool, reason: String) {
      self.isUpload = isUpload
      self.path = path
      self.isFolder = isFolder
      self.reason = reason
    }

    init?(detail: String?) {
      let parts = (detail ?? "").split(separator: HotlineServerActivity.separator, omittingEmptySubsequences: false).map(String.init)
      guard parts.count == 4 else {
        return nil
      }
      self.init(isUpload: parts[0] == "upload", path: parts[1], isFolder: parts[2] == "folder", reason: parts[3])
    }

    /// As an entry's detail, which a run of the same refusals is counted by.
    var detail: String {
      HotlineServerActivity.detail(self.isUpload ? "upload" : "download", self.path, self.isFolder ? "folder" : "", self.reason)
    }
  }

  /// The refused download or upload an entry's about.
  public var refusedTransfer: RefusedTransfer? {
    guard self.kind == .transferRefused else {
      return nil
    }
    return RefusedTransfer(detail: self.detail)
  }

  // MARK: - Details

  /// What separates the parts of `detail` that has more than one, which no name has in it.
  public static let separator: Character = "\u{1F}"

  /// The parts of `detail`, for a transfer or a change to what's shared.
  public var parts: [String] {
    (self.detail ?? "").split(separator: Self.separator, omittingEmptySubsequences: false).map(String.init)
  }

  /// A detail of several parts, each tidied and kept short on its own, as tidying would take out
  /// what separates them.
  static func detail(_ parts: String...) -> String {
    Self.detail(parts)
  }

  static func detail(_ parts: [String]) -> String {
    let each = (Self.maxDetailBytes - parts.count) / max(parts.count, 1)
    return parts.map { part in
      HotlineServerText.fitting(HotlineServerText.text(part, limit: each * 2), characters: each, bytes: each)
    }.joined(separator: String(Self.separator))
  }

  /// Why connections were turned away, or someone was disconnected, as `detail`.
  public enum Reason: String, Sendable {
    /// More new connections from one place in a minute than the server takes.
    case tooOften
    /// More connections from one place at once than the server takes.
    case tooMany
    case banned
    /// Too many failed logins from there lately.
    case lockedOut
    /// Guests can't come in.
    case noGuests
    /// The server only takes secure connections, and this one wasn't.
    case insecure
    /// It didn't say it was a Hotline app.
    case notHotline
    /// It was taking a long time to come in while others were waiting to.
    case tooSlow
    /// The server had as many people on as it takes.
    case full
    /// More were connecting, or logging in, at once than the server takes.
    case busy
    /// It stopped reading what the server sent.
    case notReading
    /// Their account was deleted.
    case accountDeleted
    /// It came from outside the networks this Mac is on, while the server's only for them.
    case outsideNetwork
    /// It kept saying more than the server allows, after being refused for it.
    case flooding
  }

  public let id: Int64
  public var kind: Kind
  /// Who it's about, or nil for the server as a whole.
  public var visitor: HotlineServerVisitor.ID?
  public var started: Date
  /// When it ended: a visit when they left, nil while they're on, and something that happened
  /// over and over when the last of it did. The same as `started` for what happened at once.
  public var ended: Date?
  /// Their name then.
  public var name: String?
  public var iconID: UInt16?
  /// The account they were in with.
  public var login: String?
  /// Where they came from.
  public var address: String?
  /// What it was: a line of chat, a name, an account's login, or why.
  public var detail: String?
  /// How many times, for things counted together.
  public var count: Int
  /// Who did it, when it was done to someone, as an admin disconnecting them: someone on the
  /// server, or the host, with their name then, or nil for the host in the app.
  public var actor: HotlineServerVisitor.ID?
  public var actorName: String?
  /// For a visit: the version their Hotline app gave, like 190 for 1.9, and whether they
  /// connected securely.
  public var clientVersion: Int?
  public var isSecure: Bool?

  public init(
    id: Int64 = 0, kind: Kind, visitor: HotlineServerVisitor.ID? = nil, started: Date = .now, ended: Date? = nil,
    name: String? = nil, iconID: UInt16? = nil, login: String? = nil, address: String? = nil, detail: String? = nil,
    count: Int = 1, actor: HotlineServerVisitor.ID? = nil, actorName: String? = nil, clientVersion: Int? = nil, isSecure: Bool? = nil
  ) {
    self.id = id
    self.kind = kind
    self.visitor = visitor
    self.started = started
    self.ended = ended
    self.name = name
    self.iconID = iconID
    self.login = login
    self.address = address
    self.detail = detail
    self.count = count
    self.actor = actor
    self.actorName = actorName
    self.clientVersion = clientVersion
    self.isSecure = isSecure
  }

  /// The same, with the id it's kept by.
  func with(id: Int64) -> HotlineServerActivity {
    HotlineServerActivity(
      id: id, kind: self.kind, visitor: self.visitor, started: self.started, ended: self.ended, name: self.name,
      iconID: self.iconID, login: self.login, address: self.address, detail: self.detail, count: self.count,
      actor: self.actor, actorName: self.actorName, clientVersion: self.clientVersion, isSecure: self.isSecure
    )
  }

  /// `reason` as `detail` has it.
  public var reason: Reason? {
    self.detail.flatMap(Reason.init(rawValue:))
  }

  /// Whether it's what came from too many places at once to count each on its own, as in a flood
  /// from all over, which is counted together, as from none of them.
  public var isFromManyPlaces: Bool {
    self.visitor == nil && self.detail == HotlineServerActivityLog.manyPlaces
  }

  /// The most of a line of chat, or a broadcast, that's kept, in bytes of UTF-8.
  public static let maxDetailBytes = 2_048
}

/// Someone a server's seen: by their account, the server's own host, or for guests, and anyone
/// who never got in, the place they came from, an IPv4 address or an IPv6 /64, as bans have it.
public struct HotlineServerVisitor: Sendable, Equatable, Identifiable {
  public typealias ID = String

  public enum Kind: Sendable, Equatable {
    case host
    case account
    case address
  }

  /// The host: this Mac's own Hotline, in as the server's admin, and the host in the app.
  public static let host: ID = "host"

  /// Someone with an account, by its login, however it's typed.
  public static func account(_ login: String) -> ID {
    "account:" + HotlineServerAccount.key(for: login)
  }

  /// Someone known by where they came from: the address, or its IPv6 /64.
  public static func address(_ address: String) -> ID {
    "address:" + HotlineServerGate.group(of: address)
  }

  public static func kind(of id: ID) -> Kind {
    id == Self.host ? .host : id.hasPrefix("account:") ? .account : .address
  }

  /// Whether `id` is one a server makes, as an imported one could say anything.
  static func isWellFormed(_ id: ID) -> Bool {
    id.utf8.count <= 300 && (id == Self.host || id.hasPrefix("account:") || id.hasPrefix("address:"))
  }

  public let id: ID
  /// The name they used last, and the others they've used, the latest first.
  public var name: String?
  public var otherNames: [String] = []
  public var iconID: UInt16?
  /// The account they were in with.
  public var login: String?
  /// Where they last came from.
  public var address: String?
  public var lastSeen: Date
  public var visits: Int = 0
  /// Connections from them that were turned away, and their logins that failed.
  public var turnedAway: Int = 0
  public var failedLogins: Int = 0
  /// Those turned away that weren't Hotline apps, as when the internet's scanned for what's on it.
  public var scans: Int = 0

  public init(id: ID, name: String? = nil, otherNames: [String] = [], iconID: UInt16? = nil, login: String? = nil, address: String? = nil, lastSeen: Date, visits: Int = 0, turnedAway: Int = 0, failedLogins: Int = 0, scans: Int = 0) {
    self.id = id
    self.name = name
    self.otherNames = otherNames
    self.iconID = iconID
    self.login = login
    self.address = address
    self.lastSeen = lastSeen
    self.visits = visits
    self.turnedAway = turnedAway
    self.failedLogins = failedLogins
    self.scans = scans
  }

  /// Whether all that came from them was a scan: connections that weren't Hotline apps, and
  /// nothing else, not a visit, or a login tried.
  public var onlyScanned: Bool {
    self.visits == 0 && self.failedLogins == 0 && self.scans > 0 && self.scans == self.turnedAway
  }

  public var kind: Kind {
    Self.kind(of: self.id)
  }

  /// Whether they can be banned, by where they last came from, which this Mac never can be.
  public var canBeBanned: Bool {
    guard self.kind != .host, let address = self.address else {
      return false
    }
    return !HotlineServerGate.isLoopback(address)
  }
}
#endif
