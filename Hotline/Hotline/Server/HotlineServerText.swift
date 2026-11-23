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

  /// A text field's text, reading no more than `limit` of its bytes, cut where a character
  /// starts, so a field sent far longer than it can be costs no more to read than one that isn't.
  static func read(_ field: HotlineTransactionField?, limit: Int) -> String? {
    guard let field else {
      return nil
    }
    guard field.data.count > limit else {
      return field.getString()
    }
    // Not partway through a character of UTF-8, which takes at most four bytes.
    var end = max(0, limit)
    while end > 0, limit - end < 3, field.data[end] & 0xC0 == 0x80 {
      end -= 1
    }
    let bytes = Array(field.data[..<end])
    return HotlineTransactionField(type: field.type, dataSize: UInt16(bytes.count), data: bytes).getString()
  }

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

  /// Text with its line breaks as `encoding`'s clients expect: carriage returns for classic ones,
  /// left as they were sent for the rest.
  static func lineBreaks(_ text: String, for encoding: HotlineTextEncoding) -> String {
    guard encoding == .macOSRoman else {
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
