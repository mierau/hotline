#if os(macOS)
import Foundation

/// A post on a server's message board: who posted it and when, and what it says, as they wrote
/// it, with the bytes a classic client wrote it in, to give other classic clients back unchanged.
public struct HotlineServerBoardPost: Sendable, Equatable, Identifiable {
  public let id: Int64
  public let posted: Date
  /// Who posted it, by the name they showed then.
  public let name: String
  public let login: String?
  public let address: String?
  /// What it says, with carriage returns for its line breaks, as boards have them.
  let said: HotlineServerText.Said
  /// Whether the host's hidden it, which keeps it, for them, but sends it to no one.
  public let isHidden: Bool

  init(id: Int64, posted: Date, name: String, login: String?, address: String?, said: HotlineServerText.Said, isHidden: Bool = false) {
    self.id = id
    self.posted = posted
    self.name = name
    self.login = login
    self.address = address
    self.said = said
    self.isHidden = isHidden
  }

  /// Who posted it, as the server's activity knows them: by their account, or for a guest, where
  /// they posted from, or nil if neither was kept.
  public var visitor: HotlineServerVisitor.ID? {
    if let login = self.login, HotlineServerAccount.key(for: login) != HotlineServerAccount.key(for: HotlineServer.guestLogin) {
      return HotlineServerVisitor.account(login)
    }
    return self.address.map(HotlineServerVisitor.address)
  }

  /// Whether whoever made it can be banned, by where they posted it from, which this Mac never
  /// can be.
  public var canBeBanned: Bool {
    guard let address = self.address, self.visitor != nil else {
      return false
    }
    return !HotlineServerGate.isLoopback(address)
  }

  /// What it says, with newlines for its line breaks.
  public var text: String {
    self.said.text.replacingOccurrences(of: "\r", with: "\n")
  }

  /// It as the board has it, for someone who reads `encoding`, as 1.9 writes posts: who posted it
  /// and when, a blank line, what it says, and a line of underscores under it, all with carriage
  /// returns, which clients split the board at. While the server hides offensive words, they're
  /// hidden in who posted it and what it says, as text alone, as a classic client's own bytes
  /// would still have them.
  func boardText(for encoding: HotlineTextEncoding, hidingWords: Bool = false) -> Data {
    let name = hidingWords ? HotlineOffensiveWords.hidden(self.name) : self.name
    var said = self.said
    if hidingWords {
      let hidden = HotlineOffensiveWords.hidden(said.text)
      if hidden != said.text {
        said = HotlineServerText.Said(hidden)
      }
    }
    var text = Data(encoding.bytes("From \(name) (\(Self.date(self.posted))):\r\r"))
    text.append(contentsOf: said.bytes(for: encoding))
    text.append(contentsOf: Array("\r".utf8) + Self.underline + Array("\r".utf8))
    return text
  }

  /// The line under each post, as 1.9 draws it.
  private static let underline = [UInt8](repeating: UInt8(ascii: "_"), count: 58)

  /// When a post was posted, as 1.9 says it in its header, in the server's own time, with no year:
  /// "Nov24 09:05".
  static func date(_ date: Date) -> String {
    let style = Date.VerbatimFormatStyle(
      format: "\(month: .abbreviated)\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
      locale: Locale(identifier: "en_US_POSIX"), timeZone: .current, calendar: Calendar(identifier: .gregorian)
    )
    return date.formatted(style)
  }

  /// What someone posted, with any line that would read as the line between posts, or a post's
  /// header, changed so it can't, as no post should be able to look like another, someone
  /// else's, under it.
  static func unforgeable(_ said: HotlineServerText.Said) -> HotlineServerText.Said {
    let lines = said.text.components(separatedBy: "\r")
    let kept = lines.map(Self.unforgeable)
    guard kept != lines else {
      return said
    }
    // Changed, it's the text, in their encoding, as it now says.
    let text = kept.joined(separator: "\r")
    guard said.original != nil else {
      return HotlineServerText.Said(text)
    }
    return HotlineServerText.Said(text: text, original: said.originalEncoding.bytes(text), in: said.originalEncoding)
  }

  /// A line of a post as it can be: a run of the characters boards draw lines between posts
  /// with, as long as clients take for one, becomes a short dash, and a line that reads as a
  /// post's header is set off with a "> ".
  private static func unforgeable(_ line: String) -> String {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    let dividers: Set<Character> = ["_", "-", "=", "~", "*"]
    if let first = trimmed.first, let last = trimmed.last, dividers.contains(first), dividers.contains(last),
       trimmed.filter({ dividers.contains($0) }).count >= 5 {
      return "—"
    }
    if trimmed.hasPrefix("From "), trimmed.contains("("), trimmed.hasSuffix(")") || trimmed.hasSuffix("):") {
      return "> " + line
    }
    return line
  }

  /// The board as one piece, for someone who reads `encoding`: the newest of `posts` first, as many
  /// whole ones as fit in `limit` bytes, rather than the oldest cut off partway.
  static func board(_ posts: [HotlineServerBoardPost], for encoding: HotlineTextEncoding, limit: Int) -> Data {
    var board = Data()
    for post in posts {
      let text = post.boardText(for: encoding)
      guard board.count + text.count <= limit else {
        break
      }
      board.append(text)
    }
    return board
  }
}

/// How text a classic client wrote is kept with what it says: the encoding of its bytes, as a
/// number, or nil for a modern client's, which has none.
enum HotlineServerTextEncodingCode {
  static func code(for said: HotlineServerText.Said) -> Int64? {
    guard said.original != nil else {
      return nil
    }
    return said.originalEncoding == .shiftJIS ? 2 : 1
  }

  static func encoding(for code: Int64?) -> HotlineTextEncoding {
    code == 2 ? .shiftJIS : .macOSRoman
  }

  /// Text as it was kept, with the bytes a classic client wrote it in, if one did.
  static func said(_ text: String, original: Data?, code: Int64?) -> HotlineServerText.Said {
    guard let original, code != nil else {
      return HotlineServerText.Said(text)
    }
    return HotlineServerText.Said(text: text, original: Array(original), in: Self.encoding(for: code))
  }
}
#endif
