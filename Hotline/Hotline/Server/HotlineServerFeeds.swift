#if os(macOS)
import CryptoKit
import Foundation

/// A feed a topic in the news takes articles from, RSS or Atom, as the host's shown it. A topic
/// can have several.
public struct HotlineServerNewsFeed: Sendable, Equatable, Identifiable {
  /// Its own number, which stays the same however it's checked.
  public let id: Int64
  /// The topic, which the protocol calls a category.
  public let topic: Int64
  /// Where it's fetched from.
  public let url: URL
  /// What the feed calls itself, once it's been read.
  public let title: String?
  /// When it was last checked, and why that didn't work, when it didn't.
  public let checked: Date?
  public let problem: String?
  /// Whether it came from a backup, and waits for the host to check it before it's checked by
  /// itself, as the host didn't choose where it's fetched from.
  public let isPaused: Bool
}

/// What a feed's address gave back: how it answered, what it said, what to ask it with next time,
/// so it can say it hasn't changed in a few bytes, how long it says it's fresh for, and for a server
/// that's busy, or turning away how often it's asked, how long it asks to be left. And where it
/// ended up, after any redirects, and what its server said it is, for a web page's links to its
/// feed to be read.
public struct HotlineServerFeedResponse: Sendable {
  public var status: Int
  public var body: Data
  public var etag: String?
  public var lastModified: String?
  public var freshFor: TimeInterval?
  public var retryAfter: TimeInterval?
  public var url: URL?
  public var contentType: String?

  public init(status: Int, body: Data = Data(), etag: String? = nil, lastModified: String? = nil, freshFor: TimeInterval? = nil, retryAfter: TimeInterval? = nil, url: URL? = nil, contentType: String? = nil) {
    self.status = status
    self.body = body
    self.etag = etag
    self.lastModified = lastModified
    self.freshFor = freshFor
    self.retryAfter = retryAfter
    self.url = url
    self.contentType = contentType
  }
}

/// Fetches a feed: over the internet, as the server does, or as a test says.
public typealias HotlineServerFeedFetch = @Sendable (URLRequest) async throws -> HotlineServerFeedResponse

/// Why a topic's feed can't be used, or couldn't be read.
public enum HotlineServerFeedFailure: LocalizedError, Equatable {
  /// It's not an https address, or it has a name and password in it.
  case unusableAddress
  /// Only a topic can have a feed, not a category.
  case notATopic
  /// It couldn't be reached, for this reason.
  case unreachable(String)
  /// Its server answered with this status.
  case status(Int)
  /// It's more than a feed is taken at.
  case tooBig
  /// What's there isn't RSS or Atom.
  case notAFeed
  /// It's a web page that doesn't link to a feed that can be read, nor has one where sites
  /// usually keep them.
  case noFeedOnPage
  /// The topic has that feed already.
  case alreadyAdded
  /// The topic, or the server, has as many feeds as it takes.
  case topicFeedsFull
  case serverFeedsFull

  public var errorDescription: String? {
    switch self {
    case .unusableAddress:
      "Use the feed's web address, starting with https://, without a name or password in it."
    case .notATopic:
      "Only a topic can have a feed."
    case .unreachable(let reason):
      "The feed couldn't be reached. \(reason)"
    case .status(let code):
      "The feed's server answered “\(HTTPURLResponse.localizedString(forStatusCode: code))” (\(code))."
    case .tooBig:
      "The feed is larger than 2 MB."
    case .notAFeed:
      "That address isn't an RSS or Atom feed."
    case .noFeedOnPage:
      "That page doesn't link to an RSS or Atom feed. Try the feed's own address."
    case .alreadyAdded:
      "This topic has that feed already."
    case .topicFeedsFull:
      "A topic can have up to \(HotlineServer.newsFeedsPerTopic) feeds."
    case .serverFeedsFull:
      "Your server can have up to \(HotlineServer.newsFeedsLimit) feeds."
    }
  }
}

/// Feeds for news topics, read as Mobius reads them: RSS 2.0, RSS 1.0 and Atom, each entry known
/// by what it says it is, and what it says turned from HTML into Markdown. Fetched with no cookies,
/// asking only for what's changed since last time, no more often than the feed asks, redirected
/// only to other web addresses on the internet, and given up on past 2 MB.
enum HotlineServerFeeds {
  /// How long a fetch waits for an answer, and the most it takes.
  static let timeout: TimeInterval = 15
  static let sizeLimit = 2 * 1024 * 1024
  /// How long after a check a feed's checked again by itself, and as its topic's opened, unless it
  /// asks to be left longer, the longest it's left, however long it asks, or however many times
  /// in a row it's failed, and the longest the server goes without looking for feeds that are due.
  static let interval: TimeInterval = 30 * 60
  static let openedInterval: TimeInterval = 15 * 60
  static let longestWait: TimeInterval = 24 * 60 * 60
  static let lookInterval: TimeInterval = 5 * 60
  /// The most entries taken from a feed at once, and the longest address kept.
  static let entryLimit = 200
  static let addressLimit = 2_048
  /// The most of a title or name that's read, and of what an entry says, and the most Markdown
  /// made of it, a little more than an article holds, as it's tidied after.
  static let nameInputLimit = 4_096
  static let bodyInputLimit = 256 * 1024
  static let outputLimit = 96 * 1024
  /// The most links and pictures one article's given, and how long making it can take, at most.
  static let linkLimit = 500
  static let pictureLimit = 50
  static let conversionTime: Duration = .seconds(2)

  // MARK: - Addresses

  /// A feed's address, as typed: https, as this Mac fetches nothing else unencrypted, with a host,
  /// and without a name or password in it, or nil when it isn't one.
  static func feedAddress(_ typed: String) -> URL? {
    guard let url = Self.address(typed), url.scheme?.lowercased() == "https" else {
      return nil
    }
    return url
  }

  /// A feed's address, or a website's, as someone types it: with https:// in front of one without
  /// a scheme, as "blog.example.com", feed:// and http:// made https://, as nothing's fetched
  /// unencrypted, then as `feedAddress` takes it, or nil when it isn't one.
  static func typedAddress(_ typed: String) -> URL? {
    var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    // A feed: address, as some sites link their feeds, is what follows it.
    if text.lowercased().hasPrefix("feed:") {
      text = String(text.dropFirst("feed:".count))
      if text.hasPrefix("//") {
        text = "https:" + text
      }
    }
    if text.lowercased().hasPrefix("http://") {
      text = "https://" + text.dropFirst("http://".count)
    } else if !text.contains("://") {
      text = "https://" + text
    }
    return Self.feedAddress(text)
  }

  /// Whether a feed's redirect can be followed: to another feed's address, never to http from
  /// https, nor to this Mac or its network, as a feed's server could otherwise have the server
  /// fetch from what's only meant to be reached from here.
  static func allowsRedirect(to url: URL) -> Bool {
    Self.feedAddress(url.absoluteString) != nil && Self.isPublic(url)
  }

  /// Whether an address is somewhere on the internet: not this Mac, a name that only means
  /// something on a network, like printer.local or one without a dot, nor an address kept for
  /// private networks, link-local or carrier-grade NAT, in any form a resolver takes, as
  /// 2130706433 and 0x7f.1 are both 127.0.0.1.
  static func isPublic(_ url: URL) -> Bool {
    guard var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else {
      return false
    }
    if host.hasPrefix("["), host.hasSuffix("]") {
      host = String(host.dropFirst().dropLast())
    }
    if host.hasSuffix(".") {
      host.removeLast()
    }
    var v6 = in6_addr()
    if inet_pton(AF_INET6, host, &v6) == 1 {
      return Self.isPublic(v6)
    }
    var v4 = in_addr()
    if inet_aton(host, &v4) != 0 {
      return Self.isPublic(UInt32(bigEndian: v4.s_addr))
    }
    guard host.contains("."), host != "localhost" else {
      return false
    }
    let local = [".localhost", ".local", ".lan", ".home", ".internal", ".intranet", ".corp", ".home.arpa", ".private"]
    return !local.contains { host.hasSuffix($0) }
  }

  /// Whether an IPv4 address is on the internet, not in a range kept for something else.
  private static func isPublic(_ address: UInt32) -> Bool {
    let kept: [(network: UInt32, bits: UInt32)] = [
      (0x0000_0000, 8), (0x0A00_0000, 8), (0x6440_0000, 10), (0x7F00_0000, 8), (0xA9FE_0000, 16), (0xAC10_0000, 12),
      (0xC000_0000, 24), (0xC000_0200, 24), (0xC0A8_0000, 16), (0xC612_0000, 15), (0xC633_6400, 24), (0xCB00_7100, 24),
      (0xE000_0000, 4), (0xF000_0000, 4),
    ]
    return !kept.contains { range in
      address & (~UInt32(0) << (32 - range.bits)) == range.network
    }
  }

  /// Whether an IPv6 address is on the internet: not unspecified, this Mac, link- or site-local,
  /// unique local or multicast, nor an IPv4 address within one that isn't.
  private static func isPublic(_ address: in6_addr) -> Bool {
    let bytes = withUnsafeBytes(of: address) { Array($0) }
    let embedded = UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15])
    if bytes[0..<15].allSatisfy({ $0 == 0 }) {
      return false
    }
    if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
      return Self.isPublic(embedded)
    }
    if bytes[0] == 0x00, bytes[1] == 0x64, bytes[2] == 0xFF, bytes[3] == 0x9B, bytes[4..<12].allSatisfy({ $0 == 0 }) {
      return Self.isPublic(embedded)
    }
    switch bytes[0] {
    case 0xFC, 0xFD, 0xFF:
      return false
    case 0xFE:
      return bytes[1] & 0xC0 != 0x80 && bytes[1] & 0xC0 != 0xC0
    default:
      return true
    }
  }

  /// An http or https address, as typed, with a host, and without a name or password in it, or
  /// nil when it isn't one, as links are kept.
  static func address(_ typed: String) -> URL? {
    let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.utf8.count <= Self.addressLimit,
          let components = URLComponents(string: trimmed),
          let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = components.host, !host.isEmpty,
          components.user == nil, components.password == nil,
          let url = components.url else {
      return nil
    }
    return url
  }

  // MARK: - Fetching

  /// What a feed's asked with: what it's taken as, and what it said last time, so an unchanged
  /// feed can say so.
  static func request(for url: URL, etag: String?, lastModified: String?) -> URLRequest {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout)
    request.setValue("application/rss+xml, application/atom+xml, application/xml;q=0.9, text/xml;q=0.8, */*;q=0.5", forHTTPHeaderField: "Accept")
    // Not this Mac's language, which a feed's server needn't know.
    request.setValue("*", forHTTPHeaderField: "Accept-Language")
    if let etag {
      request.setValue(etag, forHTTPHeaderField: "If-None-Match")
    }
    if let lastModified {
      request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
    }
    return request
  }

  /// Fetches a feed over the internet, giving up past `sizeLimit`, however long it says it is.
  static let fetch: HotlineServerFeedFetch = { request in
    let (bytes, response) = try await Self.session.bytes(for: request, delegate: HotlineServerFeedRedirects())
    guard let http = response as? HTTPURLResponse else {
      throw HotlineServerFeedFailure.unreachable("It didn't answer as a web server.")
    }
    var body = Data()
    if (200..<300).contains(http.statusCode) {
      guard http.expectedContentLength <= Int64(Self.sizeLimit) else {
        throw HotlineServerFeedFailure.tooBig
      }
      for try await byte in bytes {
        body.append(byte)
        guard body.count <= Self.sizeLimit else {
          throw HotlineServerFeedFailure.tooBig
        }
      }
    }
    let now = Date.now
    return HotlineServerFeedResponse(
      status: http.statusCode, body: body, etag: http.value(forHTTPHeaderField: "ETag"), lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
      freshFor: Self.freshness(cacheControl: http.value(forHTTPHeaderField: "Cache-Control"), expires: http.value(forHTTPHeaderField: "Expires"), date: http.value(forHTTPHeaderField: "Date"), now: now),
      retryAfter: Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After"), now: now),
      url: http.url, contentType: http.value(forHTTPHeaderField: "Content-Type")
    )
  }

  /// Fetches without cookies, credentials or a cache, as a plain client of no one in particular.
  private static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = Self.timeout
    configuration.timeoutIntervalForResource = Self.timeout * 2
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpAdditionalHeaders = ["User-Agent": "Hotline"]
    return URLSession(configuration: configuration)
  }()

  /// Why a fetch failed, as the host's told it.
  static func reason(for error: any Error) -> HotlineServerFeedFailure {
    if let failure = error as? HotlineServerFeedFailure {
      return failure
    }
    switch (error as? URLError)?.code {
    case .timedOut?:
      return .unreachable("It didn't answer in time.")
    case .cannotFindHost?, .dnsLookupFailed?:
      return .unreachable("Its server couldn't be found.")
    case .notConnectedToInternet?, .networkConnectionLost?:
      return .unreachable("This Mac isn't connected to the internet.")
    case .serverCertificateUntrusted?, .serverCertificateHasBadDate?, .serverCertificateNotYetValid?, .serverCertificateHasUnknownRoot?, .secureConnectionFailed?:
      return .unreachable("Its server's certificate isn't trusted.")
    default:
      return .unreachable(error.localizedDescription)
    }
  }

  // MARK: - Timing

  /// How long until a feed's checked again after a check, by itself and as its topic's opened:
  /// `interval` and `openedInterval`, or as long as it asks, when that's longer. After failures in
  /// a row, `interval`, doubled for each after the first, or as long as its server asks, when
  /// that's longer, either way. Never longer than `longestWait`.
  static func waits(failures: Int, asked: TimeInterval?) -> (alone: TimeInterval, opened: TimeInterval) {
    let asked = max(0, asked ?? 0)
    guard failures > 0 else {
      return (min(Self.longestWait, max(Self.interval, asked)), min(Self.longestWait, max(Self.openedInterval, asked)))
    }
    let doubled = Self.interval * Double(1 << min(failures - 1, 16))
    let wait = min(Self.longestWait, max(doubled, asked))
    return (wait, wait)
  }

  /// How long a response says it's fresh for: Cache-Control's max-age, or failing that, from its
  /// Date, or now, until it Expires, or nil when it doesn't say.
  static func freshness(cacheControl: String?, expires: String?, date: String?, now: Date) -> TimeInterval? {
    for directive in (cacheControl ?? "").split(separator: ",") {
      let parts = directive.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
      if parts.count == 2, parts[0].lowercased() == "max-age" {
        return Int(parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))).map { TimeInterval(max(0, $0)) }
      }
    }
    guard let expires = expires.flatMap(Self.httpDate) else {
      return nil
    }
    return max(0, expires.timeIntervalSince(date.flatMap(Self.httpDate) ?? now))
  }

  /// How long a server asks to be left, by its Retry-After: in seconds, or until a date.
  static func retryAfter(_ value: String?, now: Date) -> TimeInterval? {
    guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
      return nil
    }
    if let seconds = Int(value) {
      return TimeInterval(max(0, seconds))
    }
    return Self.httpDate(value).map { max(0, $0.timeIntervalSince(now)) }
  }

  /// A date as HTTP gives one, like Sun, 06 Nov 1994 08:49:37 GMT.
  private static func httpDate(_ text: String) -> Date? {
    try? Date(text.trimmingCharacters(in: .whitespaces), strategy: Date.HTTPFormatStyle())
  }

  // MARK: - Reading

  /// A feed, as it's read: what it calls itself, who it's by, how long it asks to be left between
  /// checks, by RSS's ttl, and by what the syndication module says of how often it's updated, and
  /// its entries, in its order.
  struct Feed: Sendable, Equatable {
    var title: String?
    var author: String?
    var ttl: TimeInterval?
    var updates: TimeInterval?
    var entries: [Entry] = []

    /// How long it asks to be left between checks, by whichever says longer.
    var wait: TimeInterval? {
      [self.ttl, self.updates].compactMap { $0 }.max()
    }
  }

  /// An entry in a feed, as it's read.
  struct Entry: Sendable, Equatable {
    /// Its GUID, or Atom ID, and for RSS 1.0, the address it says it's about.
    var guid: String?
    var about: String?
    var title = ""
    var author: String?
    var date: Date?
    var link: String?
    var enclosure: String?
    /// What it says, in full, or in summary when that's all it has, as HTML, unless it says it's
    /// plain text.
    var content = ""
    var summary = ""
    var contentIsHTML = true
    var summaryIsHTML = true
  }

  /// A feed's entries, from what was fetched. Throws `notAFeed` for anything but RSS or Atom,
  /// and for one that declares entities of its own, which could make far more of it than it is,
  /// as the parser comes to the first declaration, before any's used, wherever it is, and however
  /// the feed's encoded. What an entity outside it would say, from a file or the web, is never read.
  static func read(_ data: Data) throws -> Feed {
    let reader = HotlineServerFeedReader()
    let parser = XMLParser(data: data)
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    parser.shouldProcessNamespaces = false
    parser.delegate = reader
    let read = parser.parse()
    guard !reader.declaresEntities, reader.isFeed, read || reader.stoppedEarly else {
      throw HotlineServerFeedFailure.notAFeed
    }
    return reader.feed
  }

  // MARK: - Articles

  /// What's known of an entry, hashed with its feed's address, so the same entry's known again,
  /// and another feed's with the same ID isn't, or nil for one that says nothing it's known by:
  /// its GUID or ID, else what it's about, else its link, else its enclosure's.
  static func identity(of entry: Entry, at url: URL) -> Data? {
    let known = [entry.guid, entry.about, entry.link.flatMap(Self.webAddress), entry.enclosure.flatMap(Self.webAddress)]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty }
    guard let known else {
      return nil
    }
    return Data(SHA256.hash(data: Data((url.absoluteString + "\n" + known).utf8)))
  }

  /// A feed's entries, oldest first: by their dates, when all have one, and otherwise as the feed
  /// lists them, newest first, turned around.
  static func oldestFirst(_ entries: [Entry]) -> [Entry] {
    guard entries.allSatisfy({ $0.date != nil }) else {
      return entries.reversed()
    }
    return entries.enumerated()
      .sorted { ($0.element.date ?? .distantPast, -$0.offset) < ($1.element.date ?? .distantPast, -$1.offset) }
      .map(\.element)
  }

  /// Who a feed's entries are by, when they don't say: its author, else what it calls itself, else
  /// where it is. Worked out once for a feed, not for each entry.
  static func poster(of feed: Feed, at url: URL) -> String {
    [feed.author, feed.title, url.host()].lazy
      .compactMap { $0.map(Self.name(from:)) }
      .first { !$0.isEmpty } ?? "Feed"
  }

  /// An article, as an entry from `url` makes one: its title, or its first words without one;
  /// who it's by, else `poster`; when, but never later than `now`, nor before 1970 and a day; and
  /// what it says, as Markdown, with its link, and its enclosure's, under it.
  static func article(from entry: Entry, poster: String, at url: URL, now: Date) -> (title: String, poster: String, posted: Date, text: String) {
    let body = Self.cut(entry.content.isEmpty ? entry.summary : entry.content, to: Self.bodyInputLimit)
    let isHTML = entry.content.isEmpty ? entry.summaryIsHTML : entry.contentIsHTML
    let base = entry.link.flatMap { Self.address($0) } ?? url
    var text = isHTML ? Self.markdown(fromHTML: body, base: base) : Self.tidied(body)
    var links: [String] = []
    if let link = entry.link.flatMap(Self.webAddress) {
      links.append(link)
    }
    if let enclosure = entry.enclosure.flatMap(Self.webAddress), !links.contains(enclosure) {
      links.append(enclosure)
    }
    let joined = links.joined(separator: "\n")
    text = text.isEmpty ? joined : joined.isEmpty ? text : text + "\n\n" + joined
    var title = Self.oneLine(Self.text(fromHTML: Self.cut(entry.title, to: Self.nameInputLimit)))
    if title.isEmpty {
      title = Self.oneLine(String(text.prefix(80)))
    }
    // A heading that only says its title again, as release notes often start, isn't said twice.
    text = Self.droppingHeading(of: text, saying: title)
    if text.isEmpty {
      text = title
    }
    let author = entry.author.map(Self.name(from:)) ?? ""
    let posted = max(min(entry.date ?? now, now), Date(timeIntervalSince1970: 86_400))
    return (title.isEmpty ? "Untitled" : title, author.isEmpty ? poster : author, posted, text)
  }

  /// A name, from an author or a title, on one line, from no more of it than a name's read from.
  private static func name(from text: String) -> String {
    Self.oneLine(Self.text(fromHTML: Self.name(fromAuthor: Self.cut(text, to: Self.nameInputLimit))))
  }

  /// Text no longer than `limit` bytes, cut where a character starts.
  static func cut(_ text: String, to limit: Int) -> String {
    guard text.utf8.count > limit else {
      return text
    }
    return String(decoding: text.utf8.prefix(limit), as: UTF8.self)
  }

  /// Markdown without its first line, and the blank lines after it, when that's a heading that
  /// says `title`, in any case.
  static func droppingHeading(of text: String, saying title: String) -> String {
    let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    guard let first = lines.first, first.hasPrefix("#") else {
      return text
    }
    let heading = first.drop { $0 == "#" }
    guard heading.first == " ", Self.oneLine(String(heading)).caseInsensitiveCompare(Self.oneLine(title)) == .orderedSame else {
      return text
    }
    return String(lines.count > 1 ? lines[1] : "").trimmingCharacters(in: .newlines)
  }

  /// A name, from RSS's author, which is an email address and maybe a name in parentheses:
  /// the name, when there is one.
  private static func name(fromAuthor author: String) -> String {
    if let open = author.firstIndex(of: "("), let close = author.lastIndex(of: ")"), open < close {
      let name = author[author.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
      if !name.isEmpty {
        return name
      }
    }
    return author
  }

  /// An http or https address, or nil.
  static func webAddress(_ text: String) -> String? {
    Self.address(text)?.absoluteString
  }

  /// Text on one line, with its runs of space as one.
  static func oneLine(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
  }

  /// Plain text, with no more than one blank line in a row, nor spaces at its lines' ends.
  static func tidied(_ text: String) -> String {
    var lines: [Substring] = []
    var blank = 0
    for line in text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
      var kept = line
      while let last = kept.last, last.isWhitespace {
        kept.removeLast()
      }
      if kept.isEmpty {
        blank += 1
        guard blank == 1, !lines.isEmpty else {
          continue
        }
      } else {
        blank = 0
      }
      lines.append(kept)
    }
    while lines.last?.isEmpty == true {
      lines.removeLast()
    }
    return lines.joined(separator: "\n")
  }

  // MARK: - HTML

  /// HTML as plain text, for titles and names: paragraphs and headings apart, line breaks kept,
  /// list items as bullets, what's in scripts, styles and comments left out, and character
  /// references read.
  static func text(fromHTML html: String) -> String {
    Self.convert(html, markdown: false, base: nil)
  }

  /// HTML as Markdown, as Hotline shows what people write: as `text(fromHTML:)` has it, with links
  /// as [their words](where they go), taken from `base` when they're relative, and pictures as
  /// ![what they are](where they are), but not those of a pixel, which only tell a site who looked,
  /// bold, italic, underline, struck through and code as Hotline marks them, headings, quotes,
  /// lists, code blocks and lines across. Only web addresses are kept. Classic Hotline shows the
  /// marks as they're written, as it does whatever people write in Hotline.
  static func markdown(fromHTML html: String, base: URL?) -> String {
    Self.convert(html, markdown: true, base: base)
  }

  /// HTML as text or Markdown, in about one pass over it, however it's made: where each tag ends
  /// is found once, tags are read no further than a tag can be, and no more than a few passes'
  /// worth in all, with what's left after that read as text, and no more's made than an article
  /// holds, nor for longer than `conversionTime`.
  private static func convert(_ html: String, markdown: Bool, base: URL?) -> String {
    let bytes = Array(html.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(min(bytes.count, Self.outputLimit))
    var index = 0
    let deadline = ContinuousClock.now + Self.conversionTime
    var steps = 0
    /// Where the next ">" is, from where it was last looked for, and how much reading tags can
    /// take in all.
    var nextClose = -1
    var tagBudget = bytes.count * 4 + 65_536
    var linksMade = 0
    var picturesMade = 0
    /// Whether a space is owed before the next words, as runs of white space are one.
    var space = false
    var preformatted = 0
    var skipping: [UInt8]?
    var lists: [Int?] = []
    var quotes = 0
    /// Marks around what's written, each written once there are words for it, and how many aren't.
    var marks: [(open: [UInt8], close: [UInt8], isWritten: Bool)] = []
    var unwritten = 0
    /// The link open, where its words start, and where it goes, when that's a web address.
    var link: (start: Int, url: String?)?

    /// Starts a line, in a quote, with its marks.
    func startLine() {
      if markdown, quotes > 0, out.isEmpty || out.last == 0x0A {
        for _ in 0..<quotes {
          out.append(contentsOf: [0x3E, 0x20])
        }
      }
    }

    /// Writes what's owed before words: a space, a line's quote marks, and marks waiting for words.
    func beforeWords() {
      if space, let last = out.last, last != 0x0A, last != 0x20 {
        out.append(0x20)
      }
      space = false
      startLine()
      if unwritten > 0 {
        for mark in marks.indices where !marks[mark].isWritten {
          out.append(contentsOf: marks[mark].open)
          marks[mark].isWritten = true
        }
        unwritten = 0
      }
    }

    /// Ends what's written with at least `count` line breaks, when anything's written. Marks
    /// don't go across lines, so they're closed, to open again with what's next.
    func breakLine(_ count: Int) {
      for mark in marks.indices.reversed() where marks[mark].isWritten {
        out.append(contentsOf: marks[mark].close)
        marks[mark].isWritten = false
        unwritten += 1
      }
      space = false
      while out.last == 0x20 {
        out.removeLast()
      }
      guard !out.isEmpty else {
        return
      }
      // Looking back no further than it needs to.
      var have = 0
      while have < count, have < out.count, out[out.count - 1 - have] == 0x0A {
        have += 1
      }
      for _ in have..<max(have, count) {
        out.append(0x0A)
      }
    }

    /// Writes text, its runs of white space as one space, outside preformatted text.
    func write(_ text: some Sequence<UInt8>) {
      for byte in text {
        let isSpace = byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C
        if isSpace, preformatted == 0 {
          space = true
          continue
        }
        beforeWords()
        out.append(byte)
      }
    }

    func openMark(_ mark: String, closedWith close: String? = nil) {
      guard markdown, preformatted == 0, marks.count < 16 else {
        return
      }
      marks.append((Array(mark.utf8), Array((close ?? mark).utf8), false))
      unwritten += 1
    }

    func closeMark(_ mark: String) {
      let open = Array(mark.utf8)
      guard markdown, preformatted == 0, let found = marks.lastIndex(where: { $0.open == open }) else {
        return
      }
      if marks[found].isWritten {
        out.append(contentsOf: marks[found].close)
      } else {
        unwritten -= 1
      }
      marks.remove(at: found)
    }

    /// A link's end: its words, linked, or nothing, for none, as a heading's anchor has, which a
    /// reader doesn't see, or its words alone, for an address that isn't the web's. One that's its
    /// own address is left as it is, as Hotline makes addresses links.
    func closeLink() {
      guard let open = link else {
        return
      }
      link = nil
      guard let url = open.url, open.start <= out.count, linksMade < Self.linkLimit else {
        return
      }
      linksMade += 1
      var start = open.start
      while start < out.count, out[start] == 0x20 {
        start += 1
      }
      // What its words are, worked out before anything's added, as holding onto them while adding
      // would copy everything written.
      let address = Array(url.utf8)
      let length = out.count - start
      let isAddress = length == address.count && out[start...].elementsEqual(address)
      let isPicture = length >= 2 && out[start] == 0x21 && out[start + 1] == 0x5B
      let cantBracket = length > 4_096 || out[start...].contains { $0 == 0x5B || $0 == 0x5D || $0 == 0x0A }
      if length == 0 || isAddress || isPicture {
        return
      } else if cantBracket {
        // Words that can't go between brackets, with where it goes after them.
        out.append(0x20)
        out.append(contentsOf: address)
      } else {
        out.insert(0x5B, at: start)
        out.append(contentsOf: Array("](\(url))".utf8))
      }
    }

    while index < bytes.count, out.count <= Self.outputLimit {
      steps += 1
      if steps & 0x3FFF == 0, ContinuousClock.now > deadline {
        break
      }
      let byte = bytes[index]
      if byte == UInt8(ascii: "<") {
        // A comment, to its end.
        if Self.matches(bytes, at: index, "<!--") {
          index = Self.find(bytes, "-->", from: index + 4).map { $0 + 3 } ?? bytes.count
          continue
        }
        // A tag, when there's a ">" near enough for one, read no further than a tag can be, while
        // there's time for reading tags, or else a "<" on its own. What reading takes is its tag's
        // length, or as much as a tag can be, for one that isn't, which only a page made to waste
        // time has many of, so reading tags never takes more than a few passes over it in all.
        if nextClose < index {
          nextClose = bytes[index...].firstIndex(of: UInt8(ascii: ">")) ?? Int.max
        }
        var tag: (name: [UInt8], isClosing: Bool, isEmpty: Bool, attributes: [String: String], end: Int)?
        if nextClose - index <= Self.tagLimit, tagBudget > 0 {
          tag = Self.tag(in: bytes, at: index)
          tagBudget -= tag.map { $0.end - index } ?? min(Self.tagLimit, bytes.count - index)
        }
        guard let tag else {
          if skipping == nil {
            write([byte])
          }
          index += 1
          continue
        }
        index = tag.end
        if let skipped = skipping {
          if tag.isClosing, tag.name == skipped {
            skipping = nil
          }
          continue
        }
        let name = String(decoding: tag.name, as: UTF8.self)
        switch name {
        case "script", "style", "head", "noscript", "template", "svg", "math", "iframe", "object", "title":
          if !tag.isClosing, !tag.isEmpty {
            skipping = tag.name
          }
        case "br":
          breakLine(1)
        case "h1", "h2", "h3", "h4", "h5", "h6":
          breakLine(2)
          if markdown, !tag.isClosing {
            startLine()
            out.append(contentsOf: Array(repeating: UInt8(ascii: "#"), count: Int(name.dropFirst()) ?? 1) + [0x20])
          }
        case "p", "div", "section", "article", "header", "footer", "aside", "nav", "main", "figure", "figcaption", "address", "table", "dl", "details", "summary":
          breakLine(2)
        case "blockquote":
          breakLine(2)
          if markdown {
            quotes = tag.isClosing ? max(0, quotes - 1) : min(quotes + 1, 4)
          }
        case "hr":
          breakLine(2)
          if markdown {
            startLine()
            out.append(contentsOf: Array("---".utf8))
            breakLine(2)
          }
        case "pre":
          if tag.isClosing {
            if markdown, preformatted == 1 {
              if out.last != 0x0A {
                out.append(0x0A)
              }
              startLine()
              out.append(contentsOf: Array("```".utf8))
            }
            preformatted = max(0, preformatted - 1)
            breakLine(2)
          } else {
            breakLine(2)
            if markdown, preformatted == 0 {
              startLine()
              out.append(contentsOf: Array("```\n".utf8))
            }
            preformatted += 1
          }
        case "ul", "ol":
          // Apart from what's around the outermost, and on a line of its own in another.
          if tag.isClosing {
            _ = lists.popLast()
            breakLine(lists.isEmpty ? 2 : 1)
          } else {
            breakLine(lists.isEmpty ? 2 : 1)
            if !tag.isEmpty, lists.count < 16 {
              lists.append(name == "ol" ? 0 : nil)
            }
          }
        case "li":
          breakLine(1)
          if !tag.isClosing {
            startLine()
            out.append(contentsOf: Array(repeating: 0x20, count: max(0, lists.count - 1) * 2))
            if let number = lists.last ?? nil {
              lists[lists.count - 1] = number + 1
              out.append(contentsOf: Array("\(number + 1). ".utf8))
            } else {
              out.append(contentsOf: Array((markdown ? "- " : "• ").utf8))
            }
          }
        case "tr", "dt", "dd":
          breakLine(1)
        case "td", "th":
          if tag.isClosing {
            space = true
          }
        case "b", "strong":
          tag.isClosing ? closeMark("**") : openMark("**")
        case "i", "em", "cite", "dfn", "var":
          tag.isClosing ? closeMark("*") : openMark("*")
        case "u", "ins":
          tag.isClosing ? closeMark("__") : openMark("__")
        case "s", "strike", "del":
          tag.isClosing ? closeMark("~~") : openMark("~~")
        case "code", "kbd", "samp", "tt":
          tag.isClosing ? closeMark("`") : openMark("`")
        case "a":
          // Links don't go inside links, so one opening ends any before it.
          closeLink()
          if markdown, preformatted == 0, !tag.isClosing, !tag.isEmpty, linksMade < Self.linkLimit {
            beforeWords()
            link = (out.count, tag.attributes["href"].flatMap { Self.webAddress($0, from: base) })
          }
        case "img":
          let isPixel = ["0", "1"].contains(tag.attributes["width"]) || ["0", "1"].contains(tag.attributes["height"])
          if markdown, preformatted == 0, !isPixel, picturesMade < Self.pictureLimit, let url = tag.attributes["src"].flatMap({ Self.webAddress($0, from: base) }) {
            let alt = Self.oneLine(Self.cut(tag.attributes["alt"] ?? "", to: 1_024)).filter { $0 != "[" && $0 != "]" }.prefix(200)
            beforeWords()
            out.append(contentsOf: Array("![\(alt)](\(url))".utf8))
            picturesMade += 1
          }
        default:
          break
        }
        continue
      }
      if skipping != nil {
        index += 1
        continue
      }
      if byte == UInt8(ascii: "&"), let reference = Self.reference(in: bytes, at: index) {
        write(reference.text)
        index = reference.end
        continue
      }
      write([byte])
      index += 1
    }
    closeLink()
    breakLine(0)
    return Self.tidied(String(decoding: out, as: UTF8.self))
  }

  // MARK: - A Website's Feed

  /// The most addresses tried for a website's feed, and the most links in its page kept that look
  /// like they're to one.
  static let feedCandidateLimit = 8
  static let linkedFeedLimit = 5

  /// Whether what was fetched is a web page, by what its server says it is, or how it starts.
  static func isPage(_ body: Data, contentType: String?) -> Bool {
    if contentType?.lowercased().contains("html") == true {
      return true
    }
    let start = String(decoding: body.prefix(1_024), as: UTF8.self).lowercased()
    return start.contains("<!doctype html") || start.contains("<html")
  }

  /// What a web page says of its feeds, RSS or Atom, each in the order it has them: those its
  /// head names, by `<link rel="alternate">` tags, and links anywhere in it that look like they're
  /// to a feed, by what they say they are or where they point, as an "RSS" link in its footer does.
  /// From `base`, where it ended up, or its own `<base>`, when they're relative, and with https,
  /// as nothing else is fetched.
  static func feedLinks(inPage body: Data, at base: URL) -> (named: [URL], linked: [URL]) {
    let bytes = Array(body.prefix(Self.sizeLimit))
    // For finding where scripts and styles end, in any case.
    let lowercased = bytes.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }
    var base = base
    var named: [URL] = []
    var linked: [URL] = []
    var seen: Set<String> = []
    var inHead = true
    var index = 0
    while index < bytes.count, let open = bytes[index...].firstIndex(of: UInt8(ascii: "<")) {
      // What's in a comment isn't the page's, nor what's in a script or a style, which can have
      // "<" in it, as tags.
      if Self.matches(bytes, at: open, "<!--") {
        index = Self.find(bytes, "-->", from: open + 4).map { $0 + 3 } ?? bytes.count
        continue
      }
      guard let tag = Self.tag(in: bytes, at: open) else {
        index = open + 1
        continue
      }
      index = tag.end
      let name = String(decoding: tag.name, as: UTF8.self)
      // The head's over at its end, or where the body starts.
      if (name == "head" && tag.isClosing) || (name == "body" && !tag.isClosing) {
        inHead = false
        continue
      }
      guard !tag.isClosing else {
        continue
      }
      if name == "script" || name == "style", !tag.isEmpty {
        index = Self.find(lowercased, "</\(name)", from: tag.end) ?? bytes.count
        continue
      }
      guard let href = tag.attributes["href"], let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base)?.absoluteURL else {
        continue
      }
      if name == "base", inHead {
        base = url
        continue
      }
      let isFeedType = tag.attributes["type"]?.lowercased().split(separator: ";").first.map { Self.feedTypes.contains($0.trimmingCharacters(in: .whitespaces)) } ?? false
      if name == "link", inHead, isFeedType, tag.attributes["rel"]?.lowercased().split(whereSeparator: \.isWhitespace).contains("alternate") == true {
        if let address = Self.typedAddress(url.absoluteString), seen.insert(address.absoluteString).inserted {
          named.append(address)
        }
      } else if name == "a", isFeedType || Self.looksLikeFeed(url), linked.count < Self.linkedFeedLimit {
        if let address = Self.typedAddress(url.absoluteString), seen.insert(address.absoluteString).inserted {
          linked.append(address)
        }
      }
    }
    return (named, linked)
  }

  /// Whether a link looks like it's to a feed, by where it points: a feed: address, one whose path
  /// ends in feed, rss or atom, as "/feed/", "/rss.xml", "/atom" or "/news.rss", or one that asks
  /// for one, as "?feed=rss2" does.
  static func looksLikeFeed(_ url: URL) -> Bool {
    if url.scheme?.lowercased() == "feed" {
      return true
    }
    let last = url.path().lowercased().split(separator: "/").last.map(String.init) ?? ""
    if Self.feedNames.contains(last) || last.hasSuffix(".rss") || last.hasSuffix(".atom") {
      return true
    }
    let query = url.query()?.lowercased() ?? ""
    return query.contains("feed=") || query.contains("format=rss") || query.contains("format=atom")
  }

  /// The last parts of the paths feeds are usually at.
  private static let feedNames: Set<String> = ["feed", "feeds", "rss", "rss2", "atom", "feed.xml", "rss.xml", "atom.xml", "index.xml", "rss2.xml", "feed.rss", "index.rss"]

  /// What a page's link to its feed says it is, for RSS or Atom.
  private static let feedTypes: Set<String> = ["application/rss+xml", "application/atom+xml", "application/rdf+xml", "application/xml", "text/xml"]

  /// The usual places a site keeps its feed, from its top, for a page that doesn't say where its
  /// feed is, as Jekyll, WordPress, Hugo and others put them.
  static func usualFeedAddresses(at base: URL) -> [URL] {
    ["/feed.xml", "/feed/", "/atom.xml", "/rss.xml", "/index.xml", "/rss"].compactMap { path in
      URL(string: path, relativeTo: base)?.absoluteURL
    }
  }

  /// A web address a link or picture names, from `base` when it's relative, as Markdown can hold
  /// it, with what would end it written as escapes, or nil for what isn't one.
  static func webAddress(_ reference: String, from base: URL?) -> String? {
    let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= Self.addressLimit,
          let url = URL(string: trimmed, relativeTo: base)?.absoluteURL,
          let address = Self.address(url.absoluteString) else {
      return nil
    }
    return address.absoluteString
      .replacingOccurrences(of: " ", with: "%20")
      .replacingOccurrences(of: "(", with: "%28")
      .replacingOccurrences(of: ")", with: "%29")
  }

  /// The longest a tag's read as, and the attributes kept of one, by their names in lowercase.
  private static let tagLimit = 4_096
  private static let keptAttributes: [(name: [UInt8], key: String)] = ["href", "src", "alt", "width", "height", "rel", "type"].map { (Array($0.utf8), $0) }

  /// A tag that starts at `start`, with its name in lowercase, whether it closes or is empty, the
  /// attributes links and pictures have, with their references read, and where it ends, or nil
  /// when what's there isn't one within the longest a tag's read as, as in "a < b". Quoted
  /// values can hold ">", and an unquoted one can end in "/", as an address can.
  private static func tag(in bytes: [UInt8], at start: Int) -> (name: [UInt8], isClosing: Bool, isEmpty: Bool, attributes: [String: String], end: Int)? {
    var index = start + 1
    var isClosing = false
    if index < bytes.count, bytes[index] == UInt8(ascii: "/") {
      isClosing = true
      index += 1
    }
    // A declaration, like <!DOCTYPE>, or a processing instruction, is passed over as a tag.
    let isDeclaration = index < bytes.count && (bytes[index] == UInt8(ascii: "!") || bytes[index] == UInt8(ascii: "?"))
    func isNameByte(_ byte: UInt8) -> Bool {
      (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ":") || byte == UInt8(ascii: "_")
    }
    var name: [UInt8] = []
    while index < bytes.count, name.count < 32, isNameByte(bytes[index]) {
      let byte = bytes[index]
      name.append(byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte)
      index += 1
    }
    guard !name.isEmpty || isDeclaration else {
      return nil
    }
    let limit = min(bytes.count, start + Self.tagLimit)
    var attributes: [String: String] = [:]
    /// Where an unquoted value last ended, as one that ends at the tag's end can end in "/".
    var unquotedEnd = -1
    while index < limit {
      let byte = bytes[index]
      if byte == UInt8(ascii: ">") {
        let isEmpty = index > start && bytes[index - 1] == UInt8(ascii: "/") && unquotedEnd != index
        return (name, isClosing, isEmpty || ["br", "hr", "img", "meta", "link", "input"].contains(String(decoding: name, as: UTF8.self)), attributes, index + 1)
      }
      guard isNameByte(byte) else {
        index += 1
        continue
      }
      // An attribute: its name, then its value, quoted, or up to a space or the tag's end.
      let nameStart = index
      while index < limit, isNameByte(bytes[index]) {
        index += 1
      }
      let attribute = Self.keptAttributes.first { kept in
        kept.name.count == index - nameStart && zip(kept.name, bytes[nameStart..<index]).allSatisfy { $0 == ($1 >= 0x41 && $1 <= 0x5A ? $1 + 0x20 : $1) }
      }?.key
      while index < limit, bytes[index] == 0x20 || bytes[index] == 0x09 || bytes[index] == 0x0A || bytes[index] == 0x0D {
        index += 1
      }
      guard index < limit, bytes[index] == UInt8(ascii: "=") else {
        continue
      }
      index += 1
      while index < limit, bytes[index] == 0x20 || bytes[index] == 0x09 || bytes[index] == 0x0A || bytes[index] == 0x0D {
        index += 1
      }
      var value: ArraySlice<UInt8> = []
      if index < limit, bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'") {
        let quote = bytes[index]
        let from = index + 1
        index = from
        while index < limit, bytes[index] != quote {
          index += 1
        }
        guard index < limit else {
          return nil
        }
        value = bytes[from..<index]
        index += 1
      } else {
        let from = index
        while index < limit, bytes[index] != UInt8(ascii: ">"), bytes[index] != 0x20, bytes[index] != 0x09, bytes[index] != 0x0A, bytes[index] != 0x0D {
          index += 1
        }
        value = bytes[from..<index]
        unquotedEnd = index
      }
      if let key = attribute, attributes[key] == nil {
        attributes[key] = Self.referencesRead(Array(value))
      }
    }
    return nil
  }

  /// Text with its character references read.
  private static func referencesRead(_ bytes: [UInt8]) -> String {
    var out: [UInt8] = []
    var index = 0
    while index < bytes.count {
      if bytes[index] == UInt8(ascii: "&"), let reference = Self.reference(in: bytes, at: index) {
        out.append(contentsOf: reference.text)
        index = reference.end
      } else {
        out.append(bytes[index])
        index += 1
      }
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// A character reference that starts at `start`, as "&amp;", "&#169;" or "&#xA9;", and where
  /// it ends, or nil when what's there isn't one known.
  private static func reference(in bytes: [UInt8], at start: Int) -> (text: [UInt8], end: Int)? {
    var index = start + 1
    var name: [UInt8] = []
    while index < bytes.count, name.count < 12, bytes[index] != UInt8(ascii: ";") {
      name.append(bytes[index])
      index += 1
    }
    guard index < bytes.count, bytes[index] == UInt8(ascii: ";"), !name.isEmpty else {
      return nil
    }
    let text = String(decoding: name, as: UTF8.self)
    var scalar: Unicode.Scalar?
    if text.hasPrefix("#x") || text.hasPrefix("#X") {
      scalar = UInt32(text.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init)
    } else if text.hasPrefix("#") {
      scalar = UInt32(text.dropFirst(), radix: 10).flatMap(Unicode.Scalar.init)
    } else if let named = Self.namedReferences[text] {
      return (Array(named.utf8), index + 1)
    }
    // Nothing that can't be shown, or that changes which way text runs.
    guard let scalar, scalar.value >= 0x20 || scalar == "\n" || scalar == "\t", !(0x7F...0x9F).contains(scalar.value), !(0x202A...0x202E).contains(scalar.value), !(0x2066...0x2069).contains(scalar.value) else {
      return scalar == nil ? nil : ([], index + 1)
    }
    return (Array(String(Character(scalar)).utf8), index + 1)
  }

  /// The named character references feeds use, by name.
  private static let namedReferences: [String: String] = [
    "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ensp": " ", "emsp": " ", "thinsp": " ",
    "hellip": "…", "mdash": "—", "ndash": "–", "minus": "−", "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "ldquo": "“",
    "rdquo": "”", "bdquo": "„", "laquo": "«", "raquo": "»", "lsaquo": "‹", "rsaquo": "›", "bull": "•", "middot": "·",
    "copy": "©", "reg": "®", "trade": "™", "deg": "°", "plusmn": "±", "times": "×", "divide": "÷", "frac12": "½",
    "frac14": "¼", "frac34": "¾", "para": "¶", "sect": "§", "cent": "¢", "pound": "£", "euro": "€", "yen": "¥",
    "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓", "harr": "↔", "shy": "", "zwj": "", "zwnj": "", "iexcl": "¡",
    "iquest": "¿", "dagger": "†", "Dagger": "‡", "prime": "′", "Prime": "″", "check": "✓",
  ]

  private static func matches(_ bytes: [UInt8], at index: Int, _ text: String) -> Bool {
    let pattern = Array(text.utf8)
    return index + pattern.count <= bytes.count && Array(bytes[index..<index + pattern.count]) == pattern
  }

  private static func find(_ bytes: [UInt8], _ text: String, from start: Int) -> Int? {
    let pattern = Array(text.utf8)
    guard pattern.count <= bytes.count else {
      return nil
    }
    var index = start
    while index + pattern.count <= bytes.count {
      if bytes[index] == pattern[0], Array(bytes[index..<index + pattern.count]) == pattern {
        return index
      }
      index += 1
    }
    return nil
  }
}

/// Follows a feed's redirects only as `allowsRedirect` says, and answers no request to log in,
/// which a feed never needs, and which a server on this Mac's network could otherwise have it
/// answer, as this Mac's user.
private final class HotlineServerFeedRedirects: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
    guard let url = request.url, HotlineServerFeeds.allowsRedirect(to: url) else {
      return nil
    }
    return request
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
    challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? (.performDefaultHandling, nil) : (.cancelAuthenticationChallenge, nil)
  }
}

/// Reads RSS 2.0, RSS 1.0 and Atom as they come: the feed's title and author, and each entry's
/// parts, the first of each kind it has, and for Atom content written as XHTML, that as HTML. No
/// more is kept of any element than an article could be made of, nor more entries than are taken.
private final class HotlineServerFeedReader: NSObject, XMLParserDelegate {
  private(set) var isFeed = false
  private(set) var feed = HotlineServerFeeds.Feed()
  /// Whether it stopped once it had as many entries as are taken.
  private(set) var stoppedEarly = false
  /// Whether it stopped as it declared an entity, as a feed has no need to.
  private(set) var declaresEntities = false

  /// The elements open now, by name, and their text so far.
  private var open: [(name: String, attributes: [String: String], text: String)] = []
  /// Where in `open` the entry being read is, while one is.
  private var entryAt: Int?
  private var entry = HotlineServerFeeds.Entry()
  /// Whether the entry's had a date when it was published read, or one when it was changed, as only
  /// the first of each is, however many it has.
  private var readPublished = false
  private var readChanged = false
  /// What the syndication module says of how often the feed's updated: hourly, daily, weekly,
  /// monthly or yearly, and how many times in each.
  private var updatePeriod: TimeInterval?
  private var updateFrequency: Double?
  /// How many elements deep in Atom content written as XHTML it is, which is kept as HTML.
  private var xhtml = 0
  private let dates = HotlineServerFeedDates()

  private static let textLimit = 512 * 1024
  /// The prefixes of the elements read in an entry: none, as Atom has, and RSS's modules for
  /// its full text, Dublin Core's author and date, and Atom's links. Media RSS's titles and
  /// descriptions are passed over.
  private static let prefixes: Set<String> = ["", "content", "dc", "atom"]

  func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
    let local = Self.local(name)
    if self.xhtml > 0 {
      self.xhtml += 1
      self.append(Self.tag(local, attributes))
      return
    }
    if self.open.isEmpty {
      self.isFeed = local == "rss" || local == "RDF" || local == "feed"
      guard self.isFeed else {
        parser.abortParsing()
        return
      }
    }
    self.open.append((name, attributes, ""))
    if self.entryAt == nil, local == "item" || local == "entry" {
      self.entryAt = self.open.count - 1
      self.entry = HotlineServerFeeds.Entry()
      self.entry.about = attributes["rdf:about"]
      self.readPublished = false
      self.readChanged = false
    } else if self.entryAt == self.open.count - 2, local == "content" || local == "summary", attributes["type"]?.lowercased() == "xhtml" {
      self.xhtml = 1
    }
  }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    let local = Self.local(name)
    if self.xhtml > 1 {
      self.xhtml -= 1
      self.append("</\(local)>")
      return
    }
    let wasXHTML = self.xhtml == 1
    self.xhtml = 0
    guard let element = self.open.popLast() else {
      return
    }
    let depth = self.open.count
    let parent = self.open.last.map { Self.local($0.name) }
    guard let start = self.entryAt else {
      // What the feed says of itself, in RSS's channel, or Atom's feed.
      if local == "title", parent == "channel" || (parent == "feed" && depth == 1), self.feed.title == nil {
        self.feed.title = Self.nonEmpty(element.text)
      } else if local == "name", parent == "author", depth == 2, Self.local(self.open[0].name) == "feed", self.feed.author == nil {
        self.feed.author = Self.nonEmpty(element.text)
      } else if parent == "channel", let text = Self.nonEmpty(element.text) {
        self.readTiming(local, text)
      }
      return
    }
    if depth == start {
      self.entryAt = nil
      self.feed.entries.append(self.entry)
      if self.feed.entries.count >= HotlineServerFeeds.entryLimit {
        self.stoppedEarly = true
        parser.abortParsing()
      }
      return
    }
    if depth == start + 2, local == "name", parent == "author", self.entry.author == nil {
      self.entry.author = Self.nonEmpty(element.text)
      return
    }
    guard depth == start + 1, Self.prefixes.contains(Self.prefix(element.name)) else {
      return
    }
    self.take(local, element.text, element.attributes, isXHTML: wasXHTML)
  }

  /// Something directly in the entry: the first of each kind it has.
  private func take(_ local: String, _ text: String, _ attributes: [String: String], isXHTML: Bool) {
    let isText = attributes["type"]?.lowercased() == "text"
    switch local {
    case "title":
      if self.entry.title.isEmpty {
        self.entry.title = text
      }
    case "link":
      if let href = attributes["href"] {
        switch attributes["rel"] ?? "alternate" {
        case "alternate":
          self.entry.link = self.entry.link ?? Self.nonEmpty(href)
        case "enclosure":
          self.entry.enclosure = self.entry.enclosure ?? Self.nonEmpty(href)
        default:
          break
        }
      } else {
        self.entry.link = self.entry.link ?? Self.nonEmpty(text)
      }
    case "guid", "id":
      self.entry.guid = self.entry.guid ?? Self.nonEmpty(text)
    case "enclosure":
      self.entry.enclosure = self.entry.enclosure ?? attributes["url"].flatMap(Self.nonEmpty)
    case "encoded", "content":
      if self.entry.content.isEmpty, Self.nonEmpty(text) != nil {
        self.entry.content = text
        self.entry.contentIsHTML = isXHTML || !isText
      }
    case "description", "summary":
      if self.entry.summary.isEmpty, Self.nonEmpty(text) != nil {
        self.entry.summary = text
        self.entry.summaryIsHTML = isXHTML || !isText
      }
    case "author", "creator":
      self.entry.author = self.entry.author ?? Self.nonEmpty(text)
    case "published", "pubDate", "issued":
      if !self.readPublished {
        self.readPublished = true
        self.entry.date = self.dates.date(text) ?? self.entry.date
      }
    case "date", "updated", "modified":
      if !self.readChanged, self.entry.date == nil {
        self.readChanged = true
        self.entry.date = self.dates.date(text)
      }
    default:
      break
    }
  }

  func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
    self.refuseEntities(parser)
  }

  func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
    self.refuseEntities(parser)
  }

  func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?, notationName: String?) {
    self.refuseEntities(parser)
  }

  /// How long the feed asks to be left between checks: RSS's ttl, in minutes, and the syndication
  /// module's update period and frequency, taken as daily and once when either's left out.
  private func readTiming(_ name: String, _ text: String) {
    switch name {
    case "ttl":
      if let minutes = Int(text), minutes > 0 {
        self.feed.ttl = TimeInterval(min(minutes, 525_600) * 60)
      }
    case "updatePeriod":
      if let period = Self.updatePeriods[text.lowercased()] {
        self.updatePeriod = period
        self.feed.updates = period / (self.updateFrequency ?? 1)
      }
    case "updateFrequency":
      if let frequency = Int(text), frequency > 0 {
        self.updateFrequency = Double(min(frequency, 1_000_000))
        self.feed.updates = (self.updatePeriod ?? 86_400) / Double(min(frequency, 1_000_000))
      }
    default:
      break
    }
  }

  private static let updatePeriods: [String: TimeInterval] = ["hourly": 3_600, "daily": 86_400, "weekly": 604_800, "monthly": 2_592_000, "yearly": 31_536_000]

  private func refuseEntities(_ parser: XMLParser) {
    self.declaresEntities = true
    parser.abortParsing()
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    self.append(self.xhtml > 0 ? Self.escaped(string) : string)
  }

  func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
    let string = String(decoding: CDATABlock, as: UTF8.self)
    self.append(self.xhtml > 0 ? Self.escaped(string) : string)
  }

  /// Adds to the text of the element open innermost, up to the most that's kept.
  private func append(_ string: String) {
    guard let last = self.open.indices.last, self.open[last].text.utf8.count < Self.textLimit else {
      return
    }
    self.open[last].text += string
  }

  private static func local(_ name: String) -> String {
    name.split(separator: ":").last.map(String.init) ?? name
  }

  private static func prefix(_ name: String) -> String {
    let parts = name.split(separator: ":")
    return parts.count > 1 ? String(parts[0]) : ""
  }

  private static func nonEmpty(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// An element in XHTML content, as an HTML tag, with only its link.
  private static func tag(_ name: String, _ attributes: [String: String]) -> String {
    if let href = attributes["href"] {
      return "<\(name) href=\"\(Self.escaped(href))\">"
    }
    return "<\(name)>"
  }

  private static func escaped(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
  }
}

/// Dates as feeds write them: RFC 822's, as RSS has them, with or without the day of the week or
/// seconds, in a zone by name or offset, and ISO 8601's, as Atom and Dublin Core have them.
private final class HotlineServerFeedDates {
  private let iso = ISO8601DateFormatter()
  private let isoFractional: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()
  private let formatters: [DateFormatter] = [
    "EEE, d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss zzz", "d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss zzz",
    "EEE, d MMM yyyy HH:mm Z", "EEE, d MMM yyyy HH:mm zzz", "EEE, d MMM yy HH:mm:ss Z", "yyyy-MM-dd'T'HH:mm:ssZ",
    "yyyy-MM-dd'T'HH:mmZ", "yyyy-MM-dd",
  ].map { format in
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = format
    return formatter
  }

  func date(_ text: String) -> Date? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count < 64 else {
      return nil
    }
    if let date = self.iso.date(from: trimmed) ?? self.isoFractional.date(from: trimmed) {
      return date
    }
    // "UT" is GMT, as RFC 822 has it, which the formatters don't know.
    let named = trimmed.hasSuffix(" UT") ? trimmed + "C" : trimmed
    for formatter in self.formatters {
      if let date = formatter.date(from: named) {
        return date
      }
    }
    return nil
  }
}
#endif
