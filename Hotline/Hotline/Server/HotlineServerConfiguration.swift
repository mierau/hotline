#if os(macOS)
import Foundation

/// How a server is set up: what it's called, what it says, where it listens, and who can get in.
///
/// It's kept as JSON, so a setting added later reads back with its default from an older file,
/// and one a newer version wrote is skipped.
public struct HotlineServerConfiguration: Codable, Sendable, Equatable {
  /// What it's called: one line, without invisible characters, and no longer than `nameLimit`,
  /// however it's set.
  public var name: String = "Hotline Server" {
    didSet {
      let cleaned = Self.cleanedName(self.name)
      if cleaned != self.name {
        self.name = cleaned
      }
    }
  }
  /// What it's about, as trackers list it: one line, without invisible characters, and no longer
  /// than a listing carries, however it's set.
  public var description: String = "" {
    didSet {
      let cleaned = Self.cleanedDescription(self.description)
      if cleaned != self.description {
        self.description = cleaned
      }
    }
  }
  /// Shown to everyone before they join, in Markdown, while `showsAgreement` is on.
  public var agreement: String = ""
  /// Whether the agreement's shown, which it can only be when there is one.
  public var showsAgreement: Bool = false
  /// The port people connect to without encryption. File transfers use the one after.
  public var port: UInt16 = UInt16(HotlinePorts.DefaultServerPort)
  public var encryption = Encryption()
  /// Whether guests, who log in without an account, can get in.
  public var allowsGuests: Bool = true
  /// Whether there's a message board. Off, nothing's read from it or posted to it, and its posts are
  /// kept for when it's on again.
  public var hasMessageBoard: Bool = true
  /// Whether there's news. Off, the top of it lists nothing, nothing else in it's read, posted or
  /// changed by anyone connected, its feeds aren't checked, and it's all kept for when it's on
  /// again.
  public var hasNews: Bool = true
  /// Whether swearing and slurs are hidden from everyone, in what the server sends: chat, private
  /// messages, names, and the board's posts and news's articles. What's kept stays as written.
  public var hidesOffensiveWords: Bool = false
  /// Whether it's advertised on the local network with Bonjour.
  public var advertisesOnNetwork: Bool = true
  /// Whether it's listed on `trackers`.
  public var listsOnTrackers: Bool = false
  public var trackers: [Tracker] = []
  /// Where it takes connections from.
  public var reach: Reach = .anywhere
  /// Its banners, in the order they're shown, kept in its folder's `Banners`, while
  /// `showsBanner` is on.
  public var banners: [Banner] = []
  /// Whether a banner's shown, which it can only be when there is one.
  public var showsBanner: Bool = false
  /// How often the banner changes, when there are several.
  public var bannerInterval: Duration = .seconds(300)
  /// Which banner comes next, when there are several.
  public var bannerOrder: BannerOrder = .inOrder
  /// Whether what's said in the chat is kept in the server's activity. What's said in private
  /// chats and messages never is.
  public var recordsChat: Bool = false
  /// How many days of activity are kept, or none, for none to be kept at all.
  public var activityDays: Int = 30
  /// Whether people on the internet can connect, and the name they find it by.
  public var internet = Internet()
  /// Sharing files: whether it does, and how transfers are limited. What people can change is up to
  /// their accounts, and where they can upload, to folders named for uploads.
  public var files = Files()
  public var limits = HotlineServerLimits()

  public init() {}

  /// Sharing a folder of files, which the app keeps, and hands the server.
  public struct Files: Codable, Sendable, Equatable {
    /// Whether files are shared.
    public var isOn = false
    public var downloads = TransferLimits(atOnce: 10, atOncePerPerson: 2)
    public var uploads = TransferLimits(atOnce: 5, atOncePerPerson: 2)

    public init() {}

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      let defaults = Files()
      self.isOn = try container.decodeIfPresent(Bool.self, forKey: .isOn) ?? defaults.isOn
      self.downloads = (try? container.decodeIfPresent(TransferLimits.self, forKey: .downloads)) ?? defaults.downloads
      self.uploads = (try? container.decodeIfPresent(TransferLimits.self, forKey: .uploads)) ?? defaults.uploads
    }
  }

  /// How many transfers one way go at once, and how fast, in all and for each person. Zero is no
  /// limit. Downloads past it wait in line; uploads past it are turned away to try again.
  public struct TransferLimits: Codable, Sendable, Equatable {
    public var atOnce: Int
    public var atOncePerPerson: Int
    /// Bytes a second.
    public var bytesPerSecond: Int
    public var bytesPerSecondPerPerson: Int

    public init(atOnce: Int, atOncePerPerson: Int, bytesPerSecond: Int = 0, bytesPerSecondPerPerson: Int = 0) {
      self.atOnce = Self.countsAllowed.clamp(atOnce)
      self.atOncePerPerson = Self.countsAllowed.clamp(atOncePerPerson)
      self.bytesPerSecond = Self.speedsAllowed.clamp(bytesPerSecond)
      self.bytesPerSecondPerPerson = Self.speedsAllowed.clamp(bytesPerSecondPerPerson)
    }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.init(
        atOnce: try container.decodeIfPresent(Int.self, forKey: .atOnce) ?? 0,
        atOncePerPerson: try container.decodeIfPresent(Int.self, forKey: .atOncePerPerson) ?? 0,
        bytesPerSecond: try container.decodeIfPresent(Int.self, forKey: .bytesPerSecond) ?? 0,
        bytesPerSecondPerPerson: try container.decodeIfPresent(Int.self, forKey: .bytesPerSecondPerPerson) ?? 0
      )
    }

    /// How many at once, none meaning no limit.
    public static let countsAllowed: ClosedRange<Int> = 0...10_000
    /// How fast, none meaning no limit, up to 10 GB a second.
    public static let speedsAllowed: ClosedRange<Int> = 0...10_000_000_000
  }

  /// How long activity can be kept: not at all, or a day to a year.
  public static let activityDaysAllowed: ClosedRange<Int> = 0...366

  /// Which banner comes next, when there are several: the next in the order they're in, or any
  /// other one.
  public enum BannerOrder: String, Codable, Sendable {
    case inOrder
    case random
  }

  /// A banner, ready to send, with the name of the picture it was made from.
  public struct Banner: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var kind: HotlineServerBannerImage.Kind
    public var name: String

    public init(id: UUID, kind: HotlineServerBannerImage.Kind, name: String) {
      self.id = id
      self.kind = kind
      self.name = name
    }
  }

  /// Encrypted connections, on their own port, with file transfers on the one after.
  public struct Encryption: Codable, Sendable, Equatable {
    public var isEnabled: Bool = true
    /// Only encrypted connections, which leaves out classic Hotline apps.
    public var isRequired: Bool = false
    public var port: UInt16 = UInt16(HotlinePorts.DefaultTLSPort)

    public init() {}

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? self.isEnabled
      self.isRequired = try container.decodeIfPresent(Bool.self, forKey: .isRequired) ?? self.isRequired
      self.port = HotlineServerConfiguration.portsAllowed.clamp(try container.decodeIfPresent(UInt16.self, forKey: .port) ?? self.port)
    }
  }

  /// A tracker to be listed on.
  public struct Tracker: Codable, Sendable, Equatable, Identifiable, Hashable {
    /// The port trackers take listings on, over UDP.
    public static let defaultPort: UInt16 = 5499

    public var id = UUID()
    public var host: String
    public var port: UInt16 = Self.defaultPort
    /// For trackers that only list servers that know it. Usually empty.
    public var password: String = ""

    public init(host: String, port: UInt16 = Self.defaultPort, password: String = "") {
      self.host = host
      self.port = port
      self.password = password
    }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
      self.host = String(try container.decode(String.self, forKey: .host).prefix(255))
      self.port = max(1, try container.decodeIfPresent(UInt16.self, forKey: .port) ?? self.port)
      self.password = String((try container.decodeIfPresent(String.self, forKey: .password) ?? "").prefix(255))
    }
  }

  /// Reaching the server from the internet: the router the Mac's behind is asked to let people
  /// through to it, and a name can follow its address as that changes.
  public struct Internet: Codable, Sendable, Equatable {
    /// Whether people on the internet can connect: the router's asked to open the server's ports,
    /// unless they're `forwardedByHand`. While it's off, only this Mac and the networks it's on
    /// can connect, however anyone else gets there.
    public var isOn = false
    /// Whether the host forwarded the server's ports to this Mac on their router themselves, as
    /// they have to when it can't be asked, so it isn't, and the address it's reached at is found
    /// another way.
    public var forwardedByHand = false
    /// A name it's found by, kept pointed at its address while `usesName` is on, or nil for none.
    public var name: Name?
    /// A domain of the host's own, which people connect with in place of `name`, while it points
    /// at the server, or nil for none.
    public var ownDomain: Domain?
    /// Whether a domain name's used: `ownDomain` or `name`, or both.
    public var usesName = false

    public init(isOn: Bool = false, forwardedByHand: Bool = false, name: Name? = nil, ownDomain: Domain? = nil, usesName: Bool = false) {
      self.isOn = isOn
      self.forwardedByHand = forwardedByHand
      self.name = name
      self.ownDomain = ownDomain
      self.usesName = usesName
    }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.isOn = try container.decodeIfPresent(Bool.self, forKey: .isOn) ?? false
      self.forwardedByHand = try container.decodeIfPresent(Bool.self, forKey: .forwardedByHand) ?? false
      // One that isn't a name a service gives, or a domain, is left out, whatever the file says.
      self.name = try? container.decodeIfPresent(Name.self, forKey: .name)
      self.ownDomain = try? container.decodeIfPresent(Domain.self, forKey: .ownDomain)
      self.usesName = (try container.decodeIfPresent(Bool.self, forKey: .usesName) ?? false) && self.hasDomain
    }

    /// Whether there's a domain name to use: `ownDomain`, or `name`.
    public var hasDomain: Bool {
      self.name != nil || self.ownDomain != nil
    }
  }

  /// A domain name of the host's own, as "hotline.example.com", which they point at the server
  /// themselves: with a CNAME record that points at its `Name`, which follows its address, or an
  /// A record with the address.
  public struct Domain: Codable, Sendable, Hashable {
    /// The whole domain, in lowercase, as people connect to it.
    public let host: String

    /// A domain, if `typed` is one: two or more parts of letters, digits and hyphens, with dots
    /// between, as DNS has them, whatever case it's typed in. A link typed in its place is taken
    /// too, for its domain. Addresses aren't, nor names only a local network knows.
    public init?(_ typed: String) {
      var text = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if let scheme = text.range(of: "://") {
        text = String(text[scheme.upperBound...])
      }
      if let end = text.firstIndex(where: { "/:?#".contains($0) }) {
        text = String(text[..<end])
      }
      if text.hasSuffix(".") {
        text.removeLast()
      }
      let parts = text.split(separator: ".", omittingEmptySubsequences: false)
      guard text.count <= 253, parts.count >= 2, let last = parts.last,
            parts.allSatisfy({ part in
              (1...63).contains(part.count) && !part.hasPrefix("-") && !part.hasSuffix("-")
                && part.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
            }),
            // An address's last part is a number, and Bonjour's names end in "local".
            !last.allSatisfy({ ("0"..."9").contains($0) }), last != "local" else {
        return nil
      }
      self.host = text
    }

    /// Whether it's a domain on its own, as "example.com", rather than a name on one, as
    /// "hotline.example.com", as far as can be told, which is by its having only two parts.
    /// Most DNS hosts can't give one a CNAME record.
    public var isBare: Bool {
      self.host.split(separator: ".").count == 2
    }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.singleValueContainer()
      guard let domain = Domain(try container.decode(String.self)) else {
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a domain.")
      }
      self = domain
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(self.host)
    }
  }

  /// A name a server's found by on the internet, from a service that keeps it pointed at the
  /// server's address as that changes.
  public struct Name: Codable, Sendable, Equatable {
    public enum Service: String, Codable, Sendable {
      /// DuckDNS, which gives free names under duckdns.org.
      case duckDNS
    }

    public let service: Service
    /// The name's own part, as "rustymodem" in "rustymodem.duckdns.org".
    public let label: String

    /// A name, if `typed` is one the service gives: letters, digits and hyphens, as DNS has
    /// them, whatever case it's typed in, with or without the service's own part after it.
    public init?(_ typed: String, service: Service = .duckDNS) {
      var label = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let suffix = "." + Self.domain(of: service)
      if label.hasSuffix(suffix) {
        label.removeLast(suffix.count)
      }
      guard (1...63).contains(label.count), !label.hasPrefix("-"), !label.hasSuffix("-"),
            label.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }) else {
        return nil
      }
      self.service = service
      self.label = label
    }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      let service = try container.decode(Service.self, forKey: .service)
      guard let name = Name(try container.decode(String.self, forKey: .label), service: service) else {
        throw DecodingError.dataCorruptedError(forKey: .label, in: container, debugDescription: "Not a name the service gives.")
      }
      self = name
    }

    /// A name to suggest for a server called `serverName`, as a service could give it: its
    /// letters, digits and hyphens, without accents or a leading "The", run together, so "The
    /// Rusty Modem" suggests "rustymodem". Nil for a server name with none of them, as one all in
    /// another script.
    public static func suggestion(for serverName: String) -> String? {
      let folded = serverName.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
      var words = folded.split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")) }.map(String.init)
      if words.count > 1, words.first == "the" {
        words.removeFirst()
      }
      // Hyphens only singly, and between letters and digits.
      var label = words.joined()
      while label.contains("--") {
        label = label.replacingOccurrences(of: "--", with: "-")
      }
      label = String(label.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(63))
      return Name(label.trimmingCharacters(in: CharacterSet(charactersIn: "-")))?.label
    }

    /// The whole name, as people connect to it.
    public var host: String {
      "\(self.label).\(Self.domain(of: self.service))"
    }

    static func domain(of service: Service) -> String {
      switch service {
      case .duckDNS:
        "duckdns.org"
      }
    }
  }

  /// Where connections are taken from.
  public enum Reach: String, Codable, Sendable {
    /// Any network this Mac is on, and the internet, while `internet` is on.
    case anywhere
    /// Only this Mac.
    case thisMac
  }

  /// The ports a server can listen on: each one's transfers are on the one after, so it can't be
  /// the last there is.
  public static let portsAllowed: ClosedRange<UInt16> = 1...(UInt16.max - 1)
  /// The most trackers and banners it keeps.
  public static let maxTrackers = 32
  public static let maxBanners = 32

  /// The longest its name can be, in bytes of UTF-8: the most every place it goes shows whole, as
  /// a name on the local network can be 63 bytes, in a certificate 64 characters, and on a tracker
  /// 255 bytes.
  public static let nameLimit = 63
  /// The longest its description can be, in bytes as trackers get it, in Mac OS Roman when it can
  /// be and UTF-8 when it can't: what a tracker listing carries.
  public static let descriptionLimit = 255

  /// A name as it's typed, no longer than `nameLimit`, cut at a character.
  public static func fittingName(_ name: String) -> String {
    HotlineServerText.fitting(name, characters: Self.nameLimit, bytes: Self.nameLimit)
  }

  /// A name as it goes out: one line, without invisible characters or the ones that change which
  /// way text runs, trimmed, and no longer than `nameLimit`.
  public static func cleanedName(_ name: String) -> String {
    let cleaned = HotlineServerText.name(name, limit: (characters: Self.nameLimit, bytes: Self.nameLimit))
    return cleaned.trimmingCharacters(in: .whitespaces)
  }

  /// A description as it's typed, no longer than a tracker listing carries, cut at a character.
  public static func fittingDescription(_ description: String) -> String {
    // A character's never more bytes in Mac OS Roman than in UTF-8, so text this short fits either way.
    if description.utf8.count <= Self.descriptionLimit {
      return description
    }
    // As much as fits as it would go out: in Mac OS Roman while every character so far can be,
    // and UTF-8 from the first that can't, so one that can't, added at the end, is all that's cut.
    var macRomanSize = 0
    var utf8Size = 0
    var isMacRoman = true
    var end = description.startIndex
    while end < description.endIndex {
      let next = description.index(after: end)
      let character = description[end..<next]
      utf8Size += character.utf8.count
      if isMacRoman, let bytes = character.data(using: .macOSRoman) {
        macRomanSize += bytes.count
      } else {
        isMacRoman = false
      }
      guard (isMacRoman ? macRomanSize : utf8Size) <= Self.descriptionLimit else {
        break
      }
      end = next
    }
    return String(description[..<end])
  }

  /// A description as it goes out: one line, without invisible characters, trimmed, and no longer
  /// than a tracker listing carries.
  public static func cleanedDescription(_ description: String) -> String {
    let line = HotlineServerText.name(description, limit: (characters: .max, bytes: 4 * Self.descriptionLimit))
    return Self.fittingDescription(line).trimmingCharacters(in: .whitespaces)
  }

  /// Reads one back, with everything kept to what a server can have, whatever the file says, as
  /// it may have been changed by hand, or come from somewhere else.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = HotlineServerConfiguration()
    self.name = Self.cleanedName(try container.decodeIfPresent(String.self, forKey: .name) ?? defaults.name)
    self.description = Self.cleanedDescription(try container.decodeIfPresent(String.self, forKey: .description) ?? defaults.description)
    self.agreement = String((try container.decodeIfPresent(String.self, forKey: .agreement) ?? defaults.agreement).prefix(60_000))
    self.port = Self.portsAllowed.clamp(try container.decodeIfPresent(UInt16.self, forKey: .port) ?? defaults.port)
    self.encryption = try container.decodeIfPresent(Encryption.self, forKey: .encryption) ?? defaults.encryption
    self.allowsGuests = try container.decodeIfPresent(Bool.self, forKey: .allowsGuests) ?? defaults.allowsGuests
    self.hidesOffensiveWords = try container.decodeIfPresent(Bool.self, forKey: .hidesOffensiveWords) ?? defaults.hidesOffensiveWords
    self.hasMessageBoard = try container.decodeIfPresent(Bool.self, forKey: .hasMessageBoard) ?? defaults.hasMessageBoard
    self.hasNews = try container.decodeIfPresent(Bool.self, forKey: .hasNews) ?? defaults.hasNews
    self.advertisesOnNetwork = try container.decodeIfPresent(Bool.self, forKey: .advertisesOnNetwork) ?? defaults.advertisesOnNetwork
    self.listsOnTrackers = try container.decodeIfPresent(Bool.self, forKey: .listsOnTrackers) ?? defaults.listsOnTrackers
    self.trackers = Array((try container.decodeIfPresent([Tracker].self, forKey: .trackers) ?? defaults.trackers).prefix(Self.maxTrackers))
    self.reach = (try? container.decodeIfPresent(Reach.self, forKey: .reach)) ?? defaults.reach
    self.banners = Array(((try? container.decodeIfPresent([Banner].self, forKey: .banners)) ?? defaults.banners).prefix(Self.maxBanners))
    self.bannerInterval = (Duration.seconds(10)...Duration.seconds(86_400)).clamp(try container.decodeIfPresent(Duration.self, forKey: .bannerInterval) ?? defaults.bannerInterval)
    self.bannerOrder = (try? container.decodeIfPresent(BannerOrder.self, forKey: .bannerOrder)) ?? defaults.bannerOrder
    // Shown, from a file from before they could be turned off, if there's one to show.
    self.showsAgreement = try container.decodeIfPresent(Bool.self, forKey: .showsAgreement) ?? !self.agreement.isEmpty
    self.showsBanner = try container.decodeIfPresent(Bool.self, forKey: .showsBanner) ?? !self.banners.isEmpty
    self.recordsChat = try container.decodeIfPresent(Bool.self, forKey: .recordsChat) ?? defaults.recordsChat
    self.activityDays = Self.activityDaysAllowed.clamp(try container.decodeIfPresent(Int.self, forKey: .activityDays) ?? defaults.activityDays)
    self.internet = (try? container.decodeIfPresent(Internet.self, forKey: .internet)) ?? defaults.internet
    self.files = (try? container.decodeIfPresent(Files.self, forKey: .files)) ?? defaults.files
    self.limits = try container.decodeIfPresent(HotlineServerLimits.self, forKey: .limits) ?? defaults.limits
  }
}

extension ClosedRange {
  /// `value`, or the nearest end of the range to it.
  func clamp(_ value: Bound) -> Bound {
    Swift.min(Swift.max(value, self.lowerBound), self.upperBound)
  }
}

/// What keeps one connection from getting in everyone else's way.
public struct HotlineServerLimits: Codable, Sendable, Equatable {
  /// People connected at once, logged in or not.
  public var maxConnections: Int = 250
  /// Connections from one address at once. Loopback, this Mac, has no limit, and IPv6 addresses
  /// count by their /64 network.
  public var maxConnectionsPerAddress: Int = 8
  /// New connections one address can make in a minute, before it's turned away until it slows.
  public var newConnectionsPerMinutePerAddress: Int = 20
  /// New connections taken in a second, from everyone together.
  public var newConnectionsPerSecond: Int = 40
  /// Requests someone can send in a burst, and how many more they get each second. The server
  /// takes any more from them only as fast as that, so a flood of them slows only whoever sent it.
  public var requestBurst: Int = 100
  public var requestsPerSecond: Double = 50
  /// Bytes waiting to go out to one client before it's taken to have stopped reading, and is
  /// disconnected so it doesn't hold everyone up.
  public var maxQueuedBytes: Int = 1024 * 1024
  /// How long a new connection has to say it's a Hotline client.
  public var handshakeTimeout: Duration = .seconds(10)
  /// How long it then has to log in.
  public var loginTimeout: Duration = .seconds(30)
  /// How long a classic client has to agree to the agreement.
  public var agreementTimeout: Duration = .seconds(120)
  /// People connected who haven't come in yet, still logging in or reading the agreement. When
  /// there are this many, whoever's been at it longest makes way for whoever's next.
  public var maxWaiting: Int = 64
  /// The same, from one address, or one IPv6 /64, beyond which more are turned away.
  public var maxWaitingPerAddress: Int = 4
  /// The most a client can send in one transaction.
  public var maxTransactionSize: Int = 256 * 1024
  /// Failed logins from one address, within a minute, before it has to wait a minute.
  public var maxFailedLogins: Int = 5
  /// What someone can say to others, in bytes: chat, private messages, invitations to chat and
  /// changes to how they show, which reach everyone. Up to a burst, and then so much a second.
  /// Each thing counts as at least 128 bytes, so a flood of short ones runs out too.
  public var textBurst: Int = 8_192
  public var textPerSecond: Int = 256
  /// The longest a message to the chat can be, in bytes of UTF-8, with the name of whoever sent it
  /// at the start of each of its lines, as classic servers had it.
  public var maxChatSize: Int = 8_192
  /// Private chats someone can be in at once.
  public var maxPrivateChats: Int = 32
  /// How long without doing anything before someone shows as idle.
  public var idleAfter: Duration = .seconds(600)
  /// How long a download can take to send each piece of itself before it's ended, as for a client
  /// that's stopped reading. An upload waits twice as long for each piece to come.
  public var transferTimeout: Duration = .seconds(60)

  public init() {}

  /// Reads them back, each kept to what makes sense, whatever the file says, as it may have been
  /// changed by hand, or come from somewhere else, and a limit far out of range can crash a server.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = HotlineServerLimits()
    func count(_ key: CodingKeys, _ fallback: Int, _ range: ClosedRange<Int>) throws -> Int {
      range.clamp(try container.decodeIfPresent(Int.self, forKey: key) ?? fallback)
    }
    func time(_ key: CodingKeys, _ fallback: Duration, _ range: ClosedRange<Duration>) throws -> Duration {
      range.clamp(try container.decodeIfPresent(Duration.self, forKey: key) ?? fallback)
    }
    let day = Duration.seconds(86_400)
    self.maxConnections = try count(.maxConnections, defaults.maxConnections, 1...10_000)
    self.maxConnectionsPerAddress = try count(.maxConnectionsPerAddress, defaults.maxConnectionsPerAddress, 1...10_000)
    self.newConnectionsPerMinutePerAddress = try count(.newConnectionsPerMinutePerAddress, defaults.newConnectionsPerMinutePerAddress, 1...100_000)
    self.newConnectionsPerSecond = try count(.newConnectionsPerSecond, defaults.newConnectionsPerSecond, 1...100_000)
    self.requestBurst = try count(.requestBurst, defaults.requestBurst, 1...1_000_000)
    let requestsPerSecond = try container.decodeIfPresent(Double.self, forKey: .requestsPerSecond) ?? defaults.requestsPerSecond
    self.requestsPerSecond = requestsPerSecond.isFinite ? (0.1...1_000_000).clamp(requestsPerSecond) : defaults.requestsPerSecond
    self.maxQueuedBytes = try count(.maxQueuedBytes, defaults.maxQueuedBytes, 64 * 1024...1024 * 1024 * 1024)
    self.handshakeTimeout = try time(.handshakeTimeout, defaults.handshakeTimeout, .seconds(1)...day)
    self.loginTimeout = try time(.loginTimeout, defaults.loginTimeout, .seconds(1)...day)
    self.agreementTimeout = try time(.agreementTimeout, defaults.agreementTimeout, .seconds(1)...day)
    self.maxWaiting = try count(.maxWaiting, defaults.maxWaiting, 1...100_000)
    self.maxWaitingPerAddress = try count(.maxWaitingPerAddress, defaults.maxWaitingPerAddress, 1...100_000)
    self.maxTransactionSize = try count(.maxTransactionSize, defaults.maxTransactionSize, 8 * 1024...16 * 1024 * 1024)
    self.maxFailedLogins = try count(.maxFailedLogins, defaults.maxFailedLogins, 1...1_000_000)
    self.textBurst = try count(.textBurst, defaults.textBurst, 128...16 * 1024 * 1024)
    self.textPerSecond = try count(.textPerSecond, defaults.textPerSecond, 0...16 * 1024 * 1024)
    self.maxChatSize = try count(.maxChatSize, defaults.maxChatSize, 128...64 * 1024)
    self.maxPrivateChats = try count(.maxPrivateChats, defaults.maxPrivateChats, 1...10_000)
    self.idleAfter = try time(.idleAfter, defaults.idleAfter, .zero...(day * 30))
    self.transferTimeout = try time(.transferTimeout, defaults.transferTimeout, .seconds(1)...day)
  }
}
#endif
