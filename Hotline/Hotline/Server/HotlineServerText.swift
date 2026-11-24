#if os(macOS)
import Foundation

/// How a server writes what it sends, as Hotline clients expect it, and what it takes from them.
enum HotlineServerText {
  /// A message to the chat as everyone sees it, a line at a time: the name right-aligned in 13
  /// columns, as classic clients lay chat out, then two spaces, then what was said. A longer name
  /// is never cut, nor padded after, since clients find who said something by matching the start
  /// of the line to a name. Emotes are "*** name text".
  ///
  /// Every line of it starts with the name, so no line of what someone says can pass for someone
  /// else's. Blank lines are left out, and lines past `chatLines`. It's cut, at a character, to
  /// `limit` bytes of UTF-8, and only that much of what was said is ever looked at.
  static func chatLine(from name: String, saying text: String, emote: Bool, limit: Int = .max) -> String {
    let padding = String(repeating: " ", count: max(0, 13 - name.count))
    var said = ""
    var lines = 0
    for line in self.text(text, limit: limit).split(separator: "\r") where !line.allSatisfy(\.isWhitespace) {
      said += emote ? "\r *** \(name) \(line)" : "\r\(padding)\(name):  \(line)"
      lines += 1
      guard lines < self.chatLines, said.utf8.count < limit else {
        break
      }
    }
    return self.fitting(said, characters: .max, bytes: limit)
  }

  /// The most lines one message to the chat can have.
  static let chatLines = 32

  /// A line from the server itself to the chat, which clients show as they do emotes, as no one's.
  static func notice(_ text: String) -> String {
    "\r *** \(text)"
  }

  /// What people are told about the chat being recorded: as they come in while it is, and as the
  /// host starts or stops recording it.
  static let chatIsRecorded = "Chat on this server is recorded."
  static let chatIsNowRecorded = "Chat on this server is now recorded."
  static let chatIsNoLongerRecorded = "Chat on this server is no longer recorded."

  /// What someone said, as the server's activity keeps it: tidied, and cut short.
  static func kept(_ text: String) -> String {
    let limit = HotlineServerActivity.maxDetailBytes
    return self.fitting(self.text(text, limit: limit * 2), characters: limit, bytes: limit)
  }

  // MARK: - What People Send

  /// The longest a name can be, in characters and bytes, whether someone's or an account's, and
  /// an account's login.
  static let nameLimit = (characters: 64, bytes: 256)
  /// The longest a private chat's subject can be.
  static let subjectLimit = (characters: 255, bytes: 1_024)
  /// The longest an automatic response can be, which goes to everyone who sends a message.
  static let responseLimit = (characters: 1_024, bytes: 4_096)
  /// The longest a private message or a broadcast can be, in bytes.
  static let messageLimit = 16_384

  /// A name as it can show: one line of it, without the characters that would let it look like
  /// someone else's, trimmed, and cut to `limit`.
  static func name(_ name: String, limit: (characters: Int, bytes: Int) = Self.nameLimit) -> String {
    // Room for what's left out, but no more of it read than that.
    let line = self.text(name, limit: limit.bytes * 4).replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\t", with: " ")
    let invisible = String(line.unicodeScalars.filter { !Self.isInvisible($0) })
    return self.fitting(invisible.trimmingCharacters(in: .whitespaces), characters: limit.characters, bytes: limit.bytes)
  }

  /// Text someone wrote, with every kind of line break as a carriage return, as Hotline has them,
  /// and without control characters or the ones that change which way text runs, which can make
  /// what's shown differ from what was sent. Tabs stay.
  ///
  /// Only the first `limit` bytes of it, as UTF-8, are read, so however much was sent, tidying it
  /// takes no longer than that.
  static func text(_ text: String, limit: Int = .max) -> String {
    var kept = String.UnicodeScalarView()
    var read = 0
    var afterReturn = false
    for scalar in text.unicodeScalars {
      read += UTF8.width(scalar)
      guard read <= limit else {
        break
      }
      defer { afterReturn = scalar.value == 0x0D }
      switch scalar.value {
      case 0x0A where afterReturn:
        // The second half of a CR LF.
        continue
      case 0x0A, 0x0D, 0x85, 0x2028, 0x2029:
        kept.append("\r")
      case 0x09:
        kept.append(scalar)
      case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069:
        // Marks and overrides of which way text runs.
        continue
      default:
        if scalar.properties.generalCategory != .control {
          kept.append(scalar)
        }
      }
    }
    return String(kept)
  }

  /// Text cut to at most `characters` characters and `bytes` bytes of UTF-8, at a character, so a
  /// character piled high with accents can't make it long either. It looks no further into the
  /// text than where it's cut.
  static func fitting(_ text: String, characters: Int, bytes: Int) -> String {
    // A character's at least a byte, so text this short fits either way.
    if text.utf8.count <= min(bytes, characters) {
      return text
    }
    var count = 0
    var size = 0
    var end = text.startIndex
    while end < text.endIndex {
      let next = text.index(after: end)
      size += text.utf8.distance(from: end, to: next)
      count += 1
      guard count <= characters, size <= bytes else {
        return String(text[..<end])
      }
      end = next
    }
    return text
  }

  /// Characters that take no room, which would make one name look the same as another.
  private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x00AD, 0x115F, 0x1160, 0x180E, 0x200B, 0x2060...0x2064, 0x3164, 0xFEFF, 0xFFA0:
      return true
    default:
      return false
    }
  }

  // MARK: - What People Send, Passed On

  /// Text someone sent, as it goes to others: what it says, as well as the server can read it,
  /// for modern clients, the host and the activity, and, from a classic client, the bytes it was
  /// written in, tidied as the text is, for other classic clients.
  ///
  /// Classic clients write in encodings that can't always be told apart, like Mac OS Roman,
  /// Japanese, Cyrillic or Korean. Passed on as it was written, what one wrote reads as it was
  /// meant to anyone who writes the same, as on classic servers, whatever the server made of it.
  struct Said: Sendable, Equatable {
    /// What it says.
    var text: String
    /// The bytes a classic client wrote it in, or nil for a modern client's.
    var original: [UInt8]?
    /// What `original` is written in, as far as the server can tell: Shift-JIS, or Mac OS Roman
    /// for any other.
    var originalEncoding: HotlineTextEncoding = .macOSRoman

    /// What a modern client said, or the server.
    init(_ text: String) {
      self.text = text
    }

    init(text: String, original: [UInt8]?, in encoding: HotlineTextEncoding) {
      self.text = text
      self.original = original
      self.originalEncoding = encoding.isClassic ? encoding : .macOSRoman
    }

    var isEmpty: Bool {
      self.text.isEmpty
    }

    /// It for someone who reads `encoding`, in at most `limit` bytes: a classic client's own
    /// bytes, to another classic client, and its text in their encoding to anyone else.
    func bytes(for encoding: HotlineTextEncoding, limit: Int = HotlineTransactionField.maximumDataSize) -> [UInt8] {
      if encoding.isClassic, let original {
        return Array(original.prefix(self.originalEncoding.end(of: original, limit: limit)))
      }
      return encoding.bytes(self.text, limit: limit)
    }
  }

  /// What someone wrote in `field`, read no further than `limit` bytes, cut where a character
  /// starts. It's read as `encoding` when `isSure` says that's how they write, and otherwise as
  /// clients read text they can't be sure of, which is UTF-8 if it can be, then Japanese, then
  /// Mac OS Roman. A classic client's bytes are kept too, to pass on.
  static func said(_ field: HotlineTransactionField?, limit: Int, in encoding: HotlineTextEncoding, isSure: Bool) -> Said? {
    guard let field else {
      return nil
    }
    // Unsure, only UTF-8 is read whole, so it's cut where a character of UTF-8 starts.
    let bytes = Array(field.data.prefix((isSure ? encoding : .utf8).end(of: field.data, limit: limit)))
    return Said(text: self.decode(bytes, in: encoding, isSure: isSure), original: encoding.isClassic ? bytes : nil, in: encoding)
  }

  /// Bytes someone wrote, as text: in `encoding` when `isSure`, and if it reads as that, or
  /// otherwise as clients read text they can't be sure of.
  static func decode(_ bytes: [UInt8], in encoding: HotlineTextEncoding, isSure: Bool) -> String {
    if isSure {
      let text: String? = switch encoding {
      case .utf8: String(validating: bytes, as: UTF8.self)
      case .macOSRoman: String(bytes: bytes, encoding: .macOSRoman)
      case .shiftJIS: String(bytes: bytes, encoding: .shiftJIS)
      }
      if let text {
        return text
      }
    }
    return bytes.readString(at: 0, length: bytes.count) ?? ""
  }

  /// A name, tidied as `name(_:limit:)` tidies one, and as a classic client wrote it.
  static func name(_ said: Said, limit: (characters: Int, bytes: Int) = Self.nameLimit) -> Said {
    Said(
      text: self.name(said.text, limit: limit),
      original: said.original.map { self.classicName($0, limit: limit, in: said.originalEncoding) },
      in: said.originalEncoding
    )
  }

  /// Text, tidied as `text(_:limit:)` tidies it, and as a classic client wrote it.
  static func text(_ said: Said, limit: Int = .max) -> Said {
    Said(
      text: self.text(said.text, limit: limit),
      original: said.original.map { self.classicText($0, limit: limit, in: said.originalEncoding) },
      in: said.originalEncoding
    )
  }

  /// Text no longer than `fitting(_:characters:bytes:)` keeps it, and as a classic client wrote it.
  static func fitting(_ said: Said, characters: Int, bytes: Int) -> Said {
    Said(
      text: self.fitting(said.text, characters: characters, bytes: bytes),
      original: said.original.map { Array($0.prefix(self.classicEnd(of: $0, characters: characters, bytes: bytes, in: said.originalEncoding))) },
      in: said.originalEncoding
    )
  }

  /// A message to the chat, as `chatLine(from:saying:emote:limit:)` makes one, and, from a
  /// classic client, as it wrote it.
  static func chatLine(from name: Said, saying text: Said, emote: Bool, limit: Int = .max) -> Said {
    let line = self.chatLine(from: name.text, saying: text.text, emote: emote, limit: limit)
    guard let original = text.original else {
      return Said(line)
    }
    // A name the server gave them, like "Guest", as what they write has it.
    let named = name.original ?? text.originalEncoding.bytes(name.text)
    let classic = self.classicChatLine(from: named, saying: original, emote: emote, limit: limit, in: text.originalEncoding)
    return Said(text: line, original: classic.isEmpty ? nil : classic, in: text.originalEncoding)
  }

  // MARK: - What Classic Clients Send

  /// What a classic client wrote, tidied as `text(_:limit:)` tidies text: every kind of line
  /// break a carriage return, and no control characters, read no further than `limit` bytes.
  /// The encodings classic clients write keep ASCII's control characters and line breaks where
  /// ASCII has them, and never use those bytes within a character, so this holds whichever it is.
  static func classicText(_ bytes: [UInt8], limit: Int = .max, in encoding: HotlineTextEncoding) -> [UInt8] {
    var kept: [UInt8] = []
    var afterReturn = false
    for byte in bytes.prefix(encoding.end(of: bytes, limit: limit)) {
      defer { afterReturn = byte == 0x0D }
      switch byte {
      case 0x0A where afterReturn:
        // The second half of a CR LF.
        continue
      case 0x0A, 0x0D:
        kept.append(0x0D)
      case 0x09:
        kept.append(byte)
      case 0x00..<0x20, 0x7F:
        continue
      default:
        kept.append(byte)
      }
    }
    return self.safeAsUTF8(kept) { self.text($0) }
  }

  /// A classic client's name, tidied as `name(_:limit:)` tidies one: one line, without spaces
  /// around it, and cut, at a character, to `limit`.
  static func classicName(_ bytes: [UInt8], limit: (characters: Int, bytes: Int) = Self.nameLimit, in encoding: HotlineTextEncoding) -> [UInt8] {
    let read = limit.bytes > Int.max / 4 ? Int.max : limit.bytes * 4
    let line = self.trimmingSpaces(self.classicText(bytes, limit: read, in: encoding).map { $0 == 0x0D || $0 == 0x09 ? 0x20 : $0 })
    let name = self.trimmingSpaces(Array(line.prefix(self.classicEnd(of: line, characters: limit.characters, bytes: limit.bytes, in: encoding))))
    return self.safeAsUTF8(name) { self.name($0, limit: limit) }
  }

  /// A classic client's bytes, as safe for anyone who reads them as UTF-8 as tidied text is. A
  /// modern client taken for a classic one would, so bytes that make UTF-8 are tidied as that
  /// text would be, with `tidy`, as they could otherwise turn a line around to pass for someone
  /// else's. A classic client's own text almost never makes UTF-8, and is left as it was written.
  private static func safeAsUTF8(_ bytes: [UInt8], _ tidy: (String) -> String) -> [UInt8] {
    guard bytes.contains(where: { $0 >= 0x80 }), let text = String(validating: bytes, as: UTF8.self) else {
      return bytes
    }
    return Array(tidy(text).utf8)
  }

  /// How much of what a classic client wrote fits in `characters` characters and `bytes` bytes,
  /// cut at a character.
  static func classicEnd(of bytes: [UInt8], characters: Int, bytes limit: Int, in encoding: HotlineTextEncoding) -> Int {
    let limit = min(limit, bytes.count)
    var end = 0
    var count = 0
    while end < limit, count < characters {
      let width = encoding == .shiftJIS && HotlineTextEncoding.isShiftJISLead(bytes[end]) ? 2 : 1
      guard end + width <= limit else {
        break
      }
      end += width
      count += 1
    }
    return end
  }

  /// A classic client's message to the chat, as `chatLine(from:saying:emote:limit:)` makes one,
  /// from its name and what it said as it wrote them. The name's right-aligned in 13 bytes, as
  /// classic servers have it, which lines Japanese names up too, as their characters take two
  /// bytes and two columns.
  static func classicChatLine(from name: [UInt8], saying text: [UInt8], emote: Bool, limit: Int = .max, in encoding: HotlineTextEncoding) -> [UInt8] {
    let padding = [UInt8](repeating: 0x20, count: max(0, 13 - name.count))
    var said: [UInt8] = []
    var lines = 0
    for line in self.classicText(text, limit: limit, in: encoding).split(separator: 0x0D) where !line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
      said.append(0x0D)
      if emote {
        said.append(contentsOf: Array(" *** ".utf8))
        said.append(contentsOf: name)
        said.append(0x20)
      } else {
        said.append(contentsOf: padding)
        said.append(contentsOf: name)
        said.append(contentsOf: Array(":  ".utf8))
      }
      said.append(contentsOf: line)
      lines += 1
      guard lines < self.chatLines, said.count < limit else {
        break
      }
    }
    return Array(said.prefix(encoding.end(of: said, limit: limit)))
  }

  private static func trimmingSpaces(_ bytes: [UInt8]) -> [UInt8] {
    guard let first = bytes.firstIndex(where: { $0 != 0x20 }), let last = bytes.lastIndex(where: { $0 != 0x20 }) else {
      return []
    }
    return Array(bytes[first...last])
  }

  /// Text with its line breaks as `encoding`'s clients expect: carriage returns for classic ones,
  /// left as they were sent for the rest.
  static func lineBreaks(_ text: String, for encoding: HotlineTextEncoding) -> String {
    guard encoding.isClassic else {
      return text
    }
    return text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
  }

  /// A login or password as clients send them, with every byte inverted, read back as text.
  static func deobfuscated(_ field: HotlineTransactionField?) -> String? {
    guard let field else {
      return nil
    }
    let bytes = field.data.map { 0xFF - $0 }
    return bytes.readString(at: 0, length: bytes.count) ?? ""
  }

  /// A login or password field, with every byte inverted, as clients read them.
  static func obfuscatedField(_ type: HotlineTransactionFieldType, _ text: String, encoding: HotlineTextEncoding) -> HotlineTransactionField {
    let bytes = encoding.bytes(text, limit: HotlineTransactionField.maximumDataSize).map { 0xFF - $0 }
    return HotlineTransactionField(type: type, dataSize: UInt16(bytes.count), data: bytes)
  }

  /// A Bonjour service name, which can't be longer than 63 bytes of UTF-8.
  static func serviceName(_ name: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let bytes = HotlineTextEncoding.utf8.bytes(trimmed.isEmpty ? "Hotline Server" : trimmed, limit: 63)
    return String(decoding: bytes, as: UTF8.self)
  }
}
#endif
