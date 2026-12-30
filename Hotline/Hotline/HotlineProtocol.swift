import Foundation
import NetSocket

struct HotlinePorts {
  static let DefaultServerPort: Int = 5500
  static let DefaultTrackerPort: Int = 5498
  /// The port trackers take servers' listings on, over UDP.
  static let DefaultTrackerRegistrationPort: Int = 5499
  /// The port servers usually take TLS connections on, as Mobius does unless it's set otherwise,
  /// with their file transfers on the one after.
  static let DefaultTLSPort: Int = 5600

  /// The ports a server can be on, or take TLS connections on: not 0, and not the last there is,
  /// 65535, which leaves none after it for its file transfers.
  static let valid: ClosedRange<Int> = 1...65534

  /// A server's port, or its TLS port, to connect to, if it's one a server can be on.
  static func connectionPort(_ port: Int) -> UInt16? {
    self.valid.contains(port) ? UInt16(port) : nil
  }

  /// The port a server's file transfers are on: the one after its port, or after its TLS port for
  /// transfers over TLS, which has to be one a server can be on.
  static func transferPort(after port: Int) throws -> UInt16 {
    guard self.valid.contains(port) else {
      throw HotlineTransferClientError.failedToConnect
    }
    return UInt16(port + 1)
  }
}

/// How text goes over the wire: UTF-8, as this client and newer servers write it, or as classic
/// clients and servers did, in Mac OS Roman, or in Shift-JIS on Japanese Macs.
public enum HotlineTextEncoding: Sendable, Hashable {
  case utf8
  case macOSRoman
  /// Japanese, as classic Japanese clients write it.
  case shiftJIS

  /// Whether classic clients write it, which don't read UTF-8.
  var isClassic: Bool {
    self != .utf8
  }

  /// The bytes for `text`, cut short at a whole character to fit in `limit` bytes. Mac OS Roman
  /// and Shift-JIS write characters they don't have as "?".
  func bytes(_ text: String, limit: Int = Int.max) -> [UInt8] {
    let bytes: [UInt8] = switch self {
    case .utf8:
      Array(text.utf8)
    case .macOSRoman:
      Array(text.data(using: .macOSRoman, allowLossyConversion: true) ?? Data())
    case .shiftJIS:
      Array(text.data(using: .shiftJIS, allowLossyConversion: true) ?? Data())
    }
    return Array(bytes.prefix(self.end(of: bytes, limit: limit)))
  }

  /// How much of `bytes`, written in this encoding, fits in `limit` bytes without cutting a
  /// character in half, which would make the whole field read as another encoding.
  func end(of bytes: [UInt8], limit: Int) -> Int {
    guard bytes.count > limit else {
      return bytes.count
    }
    let limit = max(0, limit)
    switch self {
    case .utf8:
      // A continuation byte just past the cut means it's inside one, so cut before that one
      // starts, which is no more than three bytes back. Further back, it isn't UTF-8 anyway, as
      // a classic client's text that's only read as UTF-8 first can be.
      var end = limit
      while end > 0, limit - end < 3, bytes[end] & 0b1100_0000 == 0b1000_0000 {
        end -= 1
      }
      return end
    case .macOSRoman:
      return limit
    case .shiftJIS:
      // Where characters start can only be told from the beginning.
      var end = 0
      while end < limit {
        let width = Self.isShiftJISLead(bytes[end]) ? 2 : 1
        guard end + width <= limit else {
          break
        }
        end += width
      }
      return end
    }
  }

  /// Whether a byte starts a character of two bytes in Shift-JIS.
  static func isShiftJISLead(_ byte: UInt8) -> Bool {
    (0x81...0x9F).contains(byte) || (0xE0...0xFC).contains(byte)
  }

  /// Whether a byte can be the second of a character of two bytes in Shift-JIS.
  static func isShiftJISTrail(_ byte: UInt8) -> Bool {
    (0x40...0x7E).contains(byte) || (0x80...0xFC).contains(byte)
  }

  /// What text someone sent shows of how they write.
  enum Evidence: Equatable {
    /// UTF-8, as modern clients write.
    case utf8
    /// Japanese, in Shift-JIS.
    case japanese
    /// A classic client's, and not Japanese: Mac OS Roman, most likely, or another of the
    /// encodings classic Macs had, which can't be told apart from it.
    case notJapanese
    /// A classic client's, Japanese or not, as short text often can't say.
    case classic
  }

  /// What text someone sent shows of how they write, or nil when it's all ASCII, which reads the
  /// same in every encoding.
  ///
  /// Text with bytes beyond ASCII that are valid UTF-8 is UTF-8. Anything else is a classic
  /// client's. It's Japanese when it's sure to be, as text with hiragana all through it is, and
  /// not when it can't be, as Shift-JIS follows every byte that starts a character of two with
  /// one that ends it. Short Mac OS Roman text can pass for Japanese otherwise, as "très" does for
  /// "tr峻", so anything less is left unsaid.
  static func evidence(in bytes: [UInt8]) -> Evidence? {
    guard bytes.contains(where: { $0 >= 0x80 }) else {
      return nil
    }
    if String(validating: bytes, as: UTF8.self) != nil {
      return .utf8
    }
    var characters = 0
    var hiragana = 0
    var index = 0
    while index < bytes.count {
      let byte = bytes[index]
      characters += 1
      guard Self.isShiftJISLead(byte) else {
        index += 1
        continue
      }
      // Cut off at its end, as a field that was too long can be, it says nothing.
      guard index + 1 < bytes.count else {
        break
      }
      let trail = bytes[index + 1]
      guard Self.isShiftJISTrail(trail) else {
        return .notJapanese
      }
      if byte == 0x82, (0x9F...0xF1).contains(trail) {
        hiragana += 1
      }
      index += 2
    }
    // Japanese is a quarter hiragana or more, where Mac OS Roman makes one only of a "Ç" before
    // a symbol or an accented capital, as in "AÇÃO".
    return hiragana >= 2 && hiragana * 4 >= characters ? .japanese : .classic
  }

  // MARK: - Guessing

  /// Whether `bytes`, which make `text` in Shift-JIS, are Japanese, as clients guess for text
  /// they can't be sure of: a quarter or more of it Japanese, and either with hiragana all through
  /// it, as `evidence(in:)` has it, or not reading in Mac OS Roman as a Latin-alphabet language
  /// does. Short Mac OS Roman text with accents often makes Shift-JIS: "très" makes "tr峻", "für"
  /// "f殲", and "École" "ツole". What's left that can't be told apart is a kanji on its own, as
  /// "春" reads "èt".
  static func isJapanese(_ text: String, from bytes: [UInt8]) -> Bool {
    let scalars = text.unicodeScalars
    let japanese = scalars.count { (0x3000...0x9FFF).contains($0.value) }
    guard japanese > 0, japanese * 4 >= scalars.count else {
      return false
    }
    if Self.evidence(in: bytes) == .japanese {
      return true
    }
    guard let roman = String(bytes: bytes, encoding: .macOSRoman) else {
      return true
    }
    return !Self.readsAsLatin(roman)
  }

  /// Whether text reads as a Latin-alphabet language typed on a classic Mac does, like French,
  /// German, Spanish or Portuguese. Its accented letters are in words with plain ones, which are
  /// lowercase, capitalized or in capitals; come one at a time, but for pairs those languages
  /// have, like "üß" and "çã"; and are followed by a letter, a space or what ends a word, and
  /// only by letters the languages put there. Shift-JIS read as Mac OS Roman almost never does:
  /// "山田" reads "éRìc", "東京" "ìåãû", and "テスト" "ÉeÉXÉg".
  static func readsAsLatin(_ text: String) -> Bool {
    for character in text where !(character.isLetter || character.isNumber || character.isWhitespace || character.isASCII || Self.latinSymbols.contains(character)) {
      return false
    }
    for (character, next) in zip(text, text.dropFirst()) where character.isLetter && !character.isASCII {
      guard next.isLetter || next.isNumber || next.isWhitespace || Self.wordEnds.contains(next) else {
        return false
      }
    }
    for word in text.split(whereSeparator: { !$0.isLetter }) where word.contains(where: { !$0.isASCII }) {
      guard word.contains(where: \.isASCII) else {
        return false
      }
      let lowercase = word.allSatisfy(\.isLowercase)
      let capitals = word.allSatisfy(\.isUppercase)
      let capitalized = word.first?.isUppercase == true && word.dropFirst().allSatisfy(\.isLowercase)
      guard lowercase || capitals || capitalized else {
        return false
      }
      let letters = Array(word.lowercased())
      for (letter, next) in zip(letters, letters.dropFirst()) {
        if !letter.isASCII, !next.isASCII, !Self.accentedPairs.contains(String([letter, next])) {
          return false
        }
        if let followers = Self.followers[letter], !followers.contains(next) {
          return false
        }
      }
      // An accented letter, then a plain one, over and over, is how Shift-JIS reads, a
      // character at a time, and no word of these languages.
      if letters.count >= 4, letters.count.isMultiple(of: 2), letters.indices.allSatisfy({ $0.isMultiple(of: 2) != letters[$0].isASCII }) {
        return false
      }
    }
    return true
  }

  /// Symbols Mac OS Roman text has in Latin-alphabet languages: dashes, quotation marks, an
  /// ellipsis, and the like.
  private static let latinSymbols: Set<Character> = ["…", "–", "—", "“", "”", "‘", "’", "«", "»", "•", "©", "®", "™", "€", "£", "¢", "°", "·", "¿", "¡", "\u{00A0}", "§", "¶"]

  /// What can follow an accented letter that isn't a letter, a number or a space: what ends a word.
  private static let wordEnds: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "\"", "'", "-", "/", "…", "–", "—", "”", "’", "»", "·"]

  /// The accented letters that come together in these languages: German's "üß", "äß" and "öß",
  /// Portuguese's "çã" and "çõ", French's "éé", and Spanish's accented vowels beside "ñ".
  private static let accentedPairs: Set<String> = ["üß", "äß", "öß", "çã", "çõ", "éé", "áñ", "éñ", "íñ", "óñ", "úñ", "ñá", "ñé", "ñí", "ñó", "ñú"]

  /// The only letters that follow some accented ones: none after a grave accent on i, o or u,
  /// which end Italian words; vowels after "ñ"; "o", "e" or "s" after Portuguese's "ã", "e" or
  /// "s" after "õ"; and "a", "o" or "u" after "ç".
  private static let followers: [Character: Set<Character>] = [
    "ì": [], "ò": [], "ù": [],
    "ñ": ["a", "e", "i", "o", "u", "á", "é", "í", "ó", "ú"],
    "ã": ["o", "e", "s"],
    "õ": ["e", "s"],
    "ç": ["a", "o", "u", "ã", "õ", "á", "ó", "ú"],
  ]
}

public enum HotlineUserDisconnectOptions: UInt16 {
  case temporarilyBan = 1
  case permanentlyBan = 2
}

/// What a server can do beyond what classic servers can, as it says when someone logs in, in a
/// field of this app's own that classic clients and servers pass over. A server that doesn't say is
/// taken to do only what classic ones do.
public struct HotlineServerFeatures: OptionSet, Sendable {
  public let rawValue: UInt32

  public init(rawValue: UInt32) {
    self.rawValue = rawValue
  }

  /// A temporary ban can be for as long as `banLength` says, rather than classic servers' 30
  /// minutes, and is for the reason the data field gives, which whoever's banned is told.
  public static let banLengths = HotlineServerFeatures(rawValue: 1 << 0)
}

public struct HotlineUserOptions: OptionSet, Sendable {
  public let rawValue: UInt16

  public init(rawValue: UInt16) {
    self.rawValue = rawValue
  }

  public static let none: HotlineUserOptions = []

  public static let refusePrivateMessages = HotlineUserOptions(rawValue: 1 << 0)
  public static let refusePrivateChat = HotlineUserOptions(rawValue: 1 << 1)
  public static let automaticResponse = HotlineUserOptions(rawValue: 1 << 2)
}

public struct HotlineUserAccessOptions: OptionSet, Sendable {
  public let rawValue: UInt64

  public init(rawValue: UInt64) {
    self.rawValue = rawValue
  }
  
  static func accessIndexToBit(_ index: Int) -> Int {
    return 63 - index
  }
 
  // Hotline 1.9.2 default user permissions
  static let defaultAccess = Self([
    .canDownloadFiles,
    .canDownloadFolders,
    .canUploadFiles,
    .canUploadFolders,
    .canSendMessages,
    .canReadMessageBoard,
    .canPostMessageBoard,
    .canCreateChat,
    .canReadChat,
    .canSendChat,
    .canUseAnyName
  ])

  static func printAccessOptions(_ val: HotlineUserAccessOptions) {
    func formatBinaryString(_ binaryString: String) -> String {
        var formattedString = ""
        for (index, char) in binaryString.reversed().enumerated() {
            if index % 8 == 0 && index != 0 {
                formattedString.append("_")
            }
            formattedString.append(char)
        }
        return String(formattedString.reversed())
    }

    var formattedBits = String(val.rawValue, radix: 2)
    if formattedBits.count < 64 {
      formattedBits = String(repeating: "0", count: 64 - formattedBits.count) + formattedBits
    }
    formattedBits = formatBinaryString(formattedBits)
    
    print("Access Options for \(formattedBits):")
    print("")
    print("File System Maintenance")
    print("Can download files: \(val.contains(.canDownloadFiles))")
    print("Can download folders: \(val.contains(.canDownloadFolders))")
    print("Can upload files: \(val.contains(.canUploadFiles))")
    print("Can upload folders: \(val.contains(.canUploadFolders))")
    print("Can upload anywhere: \(val.contains(.canUploadAnywhere))")
    print("Can delete files: \(val.contains(.canDeleteFiles))")
    print("Can rename files: \(val.contains(.canRenameFiles))")
    print("Can move files: \(val.contains(.canMoveFiles))")
    print("Can comment files: \(val.contains(.canSetFileComment))")
    print("Can create folders: \(val.contains(.canCreateFolders))")
    print("Can delete folders: \(val.contains(.canDeleteFolders))")
    print("Can rename folders: \(val.contains(.canRenameFolders))")
    print("Can move folders: \(val.contains(.canMoveFolders))")
    print("Can comment folders: \(val.contains(.canSetFolderComment))")
    print("Can view dropboxes: \(val.contains(.canViewDropBoxes))")
    print("Can make aliases: \(val.contains(.canMakeAliases))")
    
    print("")
    print("User Maintenance")
    print("Can create accounts: \(val.contains(.canCreateUsers))")
    print("Can delete accounts: \(val.contains(.canDeleteUsers))")
    print("Can read accounts: \(val.contains(.canOpenUsers))")
    print("Can modify accounts: \(val.contains(.canModifyUsers))")
    print("Can get user info: \(val.contains(.canGetClientInfo))")
    print("Can disconnect users: \(val.contains(.canDisconnectUsers))")
    print("Cannot be disconnected: \(val.contains(.cantBeDisconnected))")
    
    print("")
    print("Messaging")
    print("Can send private messages: \(val.contains(.canSendPrivateMessages))")
    print("Can broadcast: \(val.contains(.canBroadcast))")
    
    print("")
    print("News")
    print("Can read message board: \(val.contains(.canReadMessageBoard))")
    print("Can post message board: \(val.contains(.canPostMessageBoard))")
    print("Can delete news articles: \(val.contains(.canDeleteNewsArticles))")
    print("Can create news categories: \(val.contains(.canCreateNewsCategories))")
    print("Can delete news categories: \(val.contains(.canDeleteNewsCategories))")
    print("Can create news bundles: \(val.contains(.canCreateNewsFolders))")
    print("Can delete news bundles: \(val.contains(.canDeleteNewsFolders))")
    
    print("")
    print("Chat")
    print("Can initiate private chat: \(val.contains(.canCreateChat))")
    print("Can read chat: \(val.contains(.canReadChat))")
    print("Can send chat: \(val.contains(.canSendChat))")
    
    print("")
    print("Miscellaneous")
    print("Can use any name: \(val.contains(.canUseAnyName))")
    print("Don't show agreement: \(val.contains(.canSkipAgreement))")
    print("Can change own password: \(val.contains(.canChangeOwnPassword))")
    
    print("Can close chat: \(val.contains(.canCloseChat))")
    print("Can shown in list: \(val.contains(.canShownInList))")
    print("")
  }
  
  static let canDeleteFiles = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(0))
  static let canUploadFiles = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(1))
  static let canDownloadFiles = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(2))
  static let canRenameFiles = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(3))
  static let canMoveFiles = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(4))
  static let canCreateFolders = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(5))
  static let canDeleteFolders = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(6))
  static let canRenameFolders = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(7))
  
  static let canMoveFolders = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(8))
  static let canReadChat = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(9))
  static let canSendChat = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(10))
  static let canCreateChat = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(11))
  static let canCloseChat = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(12))
  static let canShownInList = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(13))
  static let canCreateUsers = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(14))
  static let canDeleteUsers = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(15))
  
  static let canOpenUsers = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(16))
  static let canModifyUsers = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(17))
  static let canChangeOwnPassword = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(18))
  static let canSendPrivateMessages = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(19))
  static let canReadMessageBoard = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(20))
  static let canPostMessageBoard = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(21))
  /// Posting to the news, which Hotline lets you do with the board's privilege.
  static let canPostNews = HotlineUserAccessOptions.canPostMessageBoard
  static let canDisconnectUsers = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(22))
  static let cantBeDisconnected = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(23))
  
  static let canGetClientInfo = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(24))
  static let canUploadAnywhere = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(25))
  static let canUseAnyName = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(26))
  static let canSkipAgreement = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(27))
  static let canSetFileComment = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(28))
  static let canSetFolderComment = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(29))
  static let canViewDropBoxes = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(30))
  static let canMakeAliases = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(31))
  
  static let canBroadcast = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(32))
  static let canDeleteNewsArticles = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(33))
  static let canCreateNewsCategories = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(34))
  static let canDeleteNewsCategories = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(35))
  static let canCreateNewsFolders = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(36))
  static let canDeleteNewsFolders = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(37))
  static let canUploadFolders = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(38))
  static let canDownloadFolders = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(39))
  static let canSendMessages = HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(40))
}

struct HotlineTrackerListing: Identifiable, Hashable, NetSocketDecodable {
  let id = UUID()
  let address: String
  let port: UInt16
  let users: UInt16
  /// The port it takes TLS connections on, with its file transfers on the one after, if it has
  /// one. Servers that do, like Mobius, say so in the two bytes after the user count, which were
  /// always zero before, and trackers pass them on as they are.
  let tlsPort: UInt16?
  let name: String?
  let description: String?

  static func == (lhs: HotlineTrackerListing, rhs: HotlineTrackerListing) -> Bool {
    return lhs.id == rhs.id
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(self.id)
  }
  
  init(from socket: NetSocket, endian: Endian) async throws {
    // Read IP address (4 individual bytes)
    let ip1 = try await socket.read(UInt8.self)
    let ip2 = try await socket.read(UInt8.self)
    let ip3 = try await socket.read(UInt8.self)
    let ip4 = try await socket.read(UInt8.self)
    self.address = "\(ip1).\(ip2).\(ip3).\(ip4)"

    // Read port and user count (big-endian)
    self.port = try await socket.read(UInt16.self, endian: endian)
    self.users = try await socket.read(UInt16.self, endian: endian)

    // Its TLS port, if it has one a server can be on, and not its own port.
    let tlsPort = try await socket.read(UInt16.self, endian: endian)
    self.tlsPort = HotlinePorts.valid.contains(Int(tlsPort)) && tlsPort != self.port ? tlsPort : nil

    // Read pascal strings (auto-detects encoding)
    self.name = try await socket.readPascalString()
    self.description = try await socket.readPascalString()
  }
}

public struct HotlineNewsArticle: Identifiable, Sendable {
  public let id: UInt32
  public let parentID: UInt32
  public let flags: UInt32
  public let title: String
  public let username: String
  public let date: Date?
  public var flavors: [(String, UInt16)] = []
  public var path: [String] = []

  public static func == (lhs: HotlineNewsArticle, rhs: HotlineNewsArticle) -> Bool {
    return lhs.id == rhs.id
  }
}

public struct HotlineAccount: Identifiable {
  public let id: UUID = UUID()
  var name: String = ""
  var login: String = ""
  var password: String = ""
  var persisted: Bool = false
  var access: HotlineUserAccessOptions = HotlineUserAccessOptions()
  var fields: [HotlineTransactionField] = []

  init(from data: [UInt8]) {
    self.decodeFields(from: data)
    self.persisted = true
  }
  
  init(_ name: String, _ login: String, _ access: HotlineUserAccessOptions) {
    self.name = name
    self.login = login
    self.password = HotlineAccount.randomPassword()
    self.access = access
    self.persisted = false
  }

  mutating func decodeFields(from data: [UInt8]) {
    for field in HotlineTransaction.fields(in: data) {
      switch field.type {
      case .userName:
        self.name = field.getString() ?? ""
      case .userLogin:
        self.login = field.getObfuscatedString() ?? ""
      case .userPassword:
        self.password = field.getObfuscatedString() ?? ""
      case .userAccess:
        if let opts = field.getUInt64() {
          self.access = HotlineUserAccessOptions(rawValue: opts)
          HotlineUserAccessOptions.printAccessOptions(self.access)
        }
      default:
        break
      }
      self.fields.append(field)
    }
  }

  public static func == (lhs: HotlineAccount, rhs: HotlineAccount) -> Bool {
    return lhs.id == rhs.id
  }

  // Generate an initial random 21 character alphanumeric password, in the spirit of the original client
  static func randomPassword() -> String {
    return String((0..<20).map{_ in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".randomElement()!})
  }
}

extension HotlineAccount: Hashable {
  public func hash(into hasher: inout Hasher) {
    hasher.combine(self.id)
  }
}

struct HotlineNewsList: Identifiable {
  let id: UInt32
  let name: String
  let description: String
  let count: UInt32
  var path: [String] = []
  
  var articles: [HotlineNewsArticle] = []
  
  /// A category's articles as the server sends them, or nil if it's cut short before them. One that's
  /// cut short ends them, after the ones before it.
  init?(from data: [UInt8]) {
    let (name, nameLength) = data.readPString(at: 8)
    let (description, descriptionLength) = data.readPString(at: 8 + nameLength)
    guard let id = data.read(UInt32.self, at: 0),
          let count = data.read(UInt32.self, at: 4),
          let name,
          let description else {
      return nil
    }
    self.id = id
    self.count = count
    self.name = name
    self.description = description

    var offset = 8 + nameLength + descriptionLength
    for _ in 0..<count {
      guard let article = Self.article(in: data, at: &offset) else {
        break
      }
      self.articles.append(article)
    }
  }

  /// The article at `offset`, which it moves past it, or nil if it's cut short.
  private static func article(in data: [UInt8], at offset: inout Int) -> HotlineNewsArticle? {
    guard let id = data.read(UInt32.self, at: offset),
          let parentID = data.read(UInt32.self, at: offset + 12),
          let flags = data.read(UInt32.self, at: offset + 16),
          let flavorCount = data.read(UInt16.self, at: offset + 20),
          let titleLength = data.read(UInt8.self, at: offset + 22).map(Int.init),
          let title = data.readString(at: offset + 23, length: titleLength),
          let posterLength = data.read(UInt8.self, at: offset + 23 + titleLength).map(Int.init),
          let poster = data.readString(at: offset + 24 + titleLength, length: posterLength) else {
      return nil
    }
    // Without a date, for one that isn't one.
    var article = HotlineNewsArticle(id: id, parentID: parentID, flags: flags, title: title, username: poster, date: data.readDate(at: offset + 4))
    var position = offset + 24 + titleLength + posterLength
    for _ in 0..<flavorCount {
      guard let flavorLength = data.read(UInt8.self, at: position).map(Int.init),
            let flavor = data.readString(at: position + 1, length: flavorLength),
            let size = data.read(UInt16.self, at: position + 1 + flavorLength) else {
        return nil
      }
      article.flavors.append((flavor, size))
      position += 3 + flavorLength
    }
    offset = position
    return article
  }
}

public struct HotlineNewsCategory: Identifiable, Hashable, Sendable {
  public let id = UUID()
  public let type: UInt16
  public let count: UInt16
  public let name: String
  public var path: [String] = []

  public static func == (lhs: HotlineNewsCategory, rhs: HotlineNewsCategory) -> Bool {
    return lhs.id == rhs.id
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(self.id)
  }

  public init(type: UInt16, count: UInt16, name: String) {
    self.type = type
    self.count = count
    self.name = name
  }
  
  /// A bundle or category as the server sends it, or nil if it's cut short.
  init?(from data: [UInt8]) {
    guard let type = data.read(UInt16.self, at: 0) else {
      return nil
    }
    self.type = type

    // A bundle's name is after its count, and a category's after its count, GUID, and serial
    // numbers.
    if type == 2 || type == 3 {
      guard let count = data.read(UInt16.self, at: 2),
            let name = data.readPString(at: type == 2 ? 4 : 28).0 else {
        return nil
      }
      self.count = count
      self.name = name
    }
    else {
      self.count = 0
      self.name = ""
    }
  }
}


@Observable
public class HotlineFile: Identifiable, Hashable {
  public let id = UUID()
  public let type: String
  public let creator: String
  public let fileSize: UInt32
  public let name: String

  public var path: [String] = []
  public var isExpanded: Bool = false
  public var files: [HotlineFile]? = nil

  public let isFolder: Bool
  
  public var isDropboxFolder: Bool {
    guard self.isFolder,
          (self.name.range(of: "upload", options: [.caseInsensitive]) != nil) || (self.name.range(of: "drop box", options: [.caseInsensitive]) != nil) else {
      return false
    }
    return true
  }

  public static func == (lhs: HotlineFile, rhs: HotlineFile) -> Bool {
    return lhs.id == rhs.id
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(self.id)
  }
  
  init(type: String, creator: String, fileSize: UInt32, fileName: String) {
    self.type = type
    self.creator = creator
    self.fileSize = fileSize
    self.name = fileName
    
    self.isFolder = (self.type == "fldr")
    if self.isFolder {
      self.files = []
    }
  }
  
  /// A file or folder as the server lists it, or nil if it's cut short. Its reserved four bytes and
  /// its name's script are between its size and its name.
  init?(from data: [UInt8], fileEncoding: String.Encoding? = nil) {
    guard let typeRaw = data.read(UInt32.self, at: 0),
          let creatorRaw = data.read(UInt32.self, at: 4),
          let fileSize = data.read(UInt32.self, at: 8),
          let nameLength = data.read(UInt16.self, at: 18),
          20 + Int(nameLength) <= data.count else {
      return nil
    }
    let decoded = if let fileEncoding {
      String(bytes: data[20..<(20 + Int(nameLength))], encoding: fileEncoding)
    } else {
      data.readString(at: 20, length: Int(nameLength))
    }
    guard let name = decoded else {
      return nil
    }
    self.type = typeRaw.fourCharCode()
    self.creator = creatorRaw.fourCharCode()
    self.fileSize = fileSize
    self.name = name

    self.isFolder = (self.type == "fldr")
    if self.isFolder {
      self.files = []
    }
  }
}

public struct HotlineUserClientInfo: Identifiable {
  public var username: String
  public var details: String
  
  public var id: String {
    self.username
  }
}

public struct HotlineUser: Identifiable, Hashable, Sendable {
  public let id: UInt16
  public let iconID: UInt16
  public let status: UInt16
  public let name: String

  public var isAdmin: Bool {
    return ((self.status & 0x0002) != 0)
  }

  public var isIdle: Bool {
    return ((self.status & 0x0001) != 0)
  }

  public var refusesPrivateMessages: Bool {
    return ((self.status & 0x0004) != 0)
  }

  public var refusesPrivateChat: Bool {
    return ((self.status & 0x0008) != 0)
  }

  public static func == (lhs: HotlineUser, rhs: HotlineUser) -> Bool {
    return lhs.id == rhs.id
  }

  public init(id: UInt16, iconID: UInt16, status: UInt16, name: String) {
    self.id = id
    self.iconID = iconID
    self.status = status
    self.name = name
  }
  
  /// A user as the server lists them, or nil if it's cut short.
  init?(from data: [UInt8]) {
    guard let id = data.read(UInt16.self, at: 0),
          let iconID = data.read(UInt16.self, at: 2),
          let status = data.read(UInt16.self, at: 4),
          let nameLength = data.read(UInt16.self, at: 6),
          let name = data.readString(at: 8, length: Int(nameLength)) else {
      return nil
    }
    self.id = id
    self.iconID = iconID
    self.status = status
    self.name = name
  }
  
  public func hash(into hasher: inout Hasher) {
    hasher.combine(self.id)
  }

  /// The user as servers list them, with their name in `textEncoding`.
  func encoded(textEncoding: HotlineTextEncoding) -> [UInt8] {
    var data: [UInt8] = []
    data.append(self.id, endian: .big)
    data.append(self.iconID, endian: .big)
    data.append(self.status, endian: .big)
    let name = textEncoding.bytes(self.name, limit: HotlineTransactionField.maximumDataSize - 8)
    data.append(UInt16(name.count), endian: .big)
    data.append(contentsOf: name)
    return data
  }

  func encoded() -> [UInt8] {
    var data: [UInt8] = []
    data.append(self.id, endian: .big)
    data.append(self.iconID, endian: .big)
    data.append(self.status, endian: .big)

    let userNameData = name.data(using: .ascii, allowLossyConversion: true)!
    
    data.append(UInt16(userNameData.count), endian: .big)
    data.append(contentsOf: userNameData)
    
    return data
    
//    var data = Data()
//    self.encode(to: &data)
//    return data
  }
  
//  func encode(to data: inout Data) {
//    data.append(self.id, endian: .big)
//    data.append(self.iconID, endian: .big)
//    data.append(self.status, endian: .big)
//    
//    let userNameData = name.data(using: .ascii, allowLossyConversion: true)!
//    
//    data.append(UInt16(userNameData.count), endian: .big)
//    data.append(userNameData)
//  }
}

struct HotlineTransactionField {
  let type: HotlineTransactionFieldType
  let dataSize: UInt16
  let data: [UInt8]
  
  init(type: HotlineTransactionFieldType, dataSize: UInt16, data: [UInt8]) {
    self.type = type
    self.dataSize = dataSize
    self.data = data
  }
  
  init(type: HotlineTransactionFieldType, val: UInt8) {
    self.init(type: type, dataSize: UInt16(1), data: [val])
  }
  
  init(type: HotlineTransactionFieldType, val: UInt16) {
    self.init(type: type, dataSize: UInt16(2), data: [UInt8](val, endian: .big))
  }
  
  init(type: HotlineTransactionFieldType, val: UInt32) {
    self.init(type: type, dataSize: UInt16(4), data: [UInt8](val, endian: .big))
  }
  
  init(type: HotlineTransactionFieldType, val: UInt64) {
    self.init(type: type, dataSize: UInt16(8), data: [UInt8](val, endian: .big))
  }
  
  /// The most a field holds, as its size is two bytes.
  static let maximumDataSize = Int(UInt16.max)

  init(type: HotlineTransactionFieldType, string: String, encoding: String.Encoding = .ascii, encrypt: Bool = false) {
    var bytes = [UInt8](string.utf8)
    if encrypt {
        bytes = string.utf8.map { char in
            return 0xFF - char
        }
    }
    // Cut short, rather than crash, past what a field holds. What sends text that long should say
    // so before it gets here.
    if bytes.count > Self.maximumDataSize {
      bytes = Array(bytes.prefix(Self.maximumDataSize))
    }

    self.init(type: type, dataSize: UInt16(bytes.count), data: [UInt8](bytes))
  }
  
  init(type: HotlineTransactionFieldType, string: String, encrypt: Bool) {
    self.init(type: type, string: string, encoding: .ascii, encrypt: encrypt)
  }

  /// Text in `encoding`, cut short at a whole character to fit in a field.
  init(type: HotlineTransactionFieldType, text: String, encoding: HotlineTextEncoding) {
    let bytes = encoding.bytes(text, limit: Self.maximumDataSize)
    self.init(type: type, dataSize: UInt16(bytes.count), data: bytes)
  }
  
  init?(type: HotlineTransactionFieldType, path: String) {
    var components: [String] = []

    for component in path.components(separatedBy: "/") {
      if !component.isEmpty {
        components.append(component)
      }
    }

    self.init(type: type, pathComponents: components)
  }

  /// A path, or nil for one the protocol can't say: one with a name of more than 255 bytes, or too
  /// much for a field. Cutting it short would make it a different path.
  init?(type: HotlineTransactionFieldType, pathComponents: [String], fileEncoding: String.Encoding? = nil) {
    var pathData: [UInt8] = []

    guard let count = UInt16(exactly: pathComponents.count) else {
      return nil
    }
    pathData.append(count, endian: .big)
    for name in pathComponents {
      pathData.append(UInt16(0), endian: .big)

      guard let nameData = name.data(using: fileEncoding ?? .macOSRoman, allowLossyConversion: fileEncoding == nil),
            fileEncoding == nil || (!nameData.isEmpty && !nameData.contains(0)),
            let nameLength = UInt8(exactly: nameData.count) else {
        return nil
      }
      pathData.append(nameLength)
      pathData.append(contentsOf: nameData)
    }

    guard let dataSize = UInt16(exactly: pathData.count) else {
      return nil
    }
    self.init(type: type, dataSize: dataSize, data: pathData)
  }

  func getUInt8() -> UInt8? {
    return self.data.read(UInt8.self, at: 0)
  }
  
  func getUInt16() -> UInt16? {
    return self.data.read(UInt16.self, at: 0)
  }
  
  func getUInt32() -> UInt32? {
    return self.data.read(UInt32.self, at: 0)
  }
  
  func getUInt64() -> UInt64? {
    return self.data.read(UInt64.self, at: 0)
  }
  
  func getInteger() -> Int? {
    switch(self.dataSize) {
    case 1:
      if let val = self.getUInt8() {
        return Int(val)
      }
    case 2:
      if let val = self.getUInt16() {
        return Int(val)
      }
    case 4:
      if let val = self.getUInt32() {
        return Int(val)
      }
    case 8:
      // Not one too big for an Int, as a server can send, for something that's never that big.
      if let val = self.getUInt64() {
        return Int(exactly: val)
      }
    default:
      break
    }
    
    return nil
  }
  
  func getString() -> String? {
    return self.data.readString(at: 0, length: self.data.count)
  }
  
  func getObfuscatedString() -> String? {
    return String(bytes: self.data.map { 255 - $0 }, encoding: .ascii)
  }
  
  func getDecodedString() -> String? {
    return self.data.readString(at: 0, length: self.data.count)
  }
  
  func getUser() -> HotlineUser? {
    return HotlineUser(from: self.data)
  }

  func getFile(encoding: String.Encoding? = nil) -> HotlineFile? {
    return HotlineFile(from: self.data, fileEncoding: encoding)
  }

  func getNewsCategory() -> HotlineNewsCategory? {
    return HotlineNewsCategory(from: self.data)
  }

  func getNewsList() -> HotlineNewsList? {
    return HotlineNewsList(from: self.data)
  }
  
  func getAcccount() -> HotlineAccount {
    return HotlineAccount(from: self.data)
  }
}

struct HotlineTransaction {
  static let headerSize = 20
  
  var flags: UInt8 = 0
  var isReply: UInt8 = 0
  var type: HotlineTransactionType
  var id: UInt32
  var errorCode: UInt32 = 0
  var totalSize: UInt32 = UInt32(HotlineTransaction.headerSize)
  var dataSize: UInt32 = 0
  
  var fields: [HotlineTransactionField] = []
  
  init(id: UInt32, type: HotlineTransactionType) {
    self.type = type
    self.id = id
  }
  
  init?(from data: [UInt8]) {
    guard
      let flags = data.read(UInt8.self, at: 0),
      let isReply = data.read(UInt8.self, at: 1),
      let type = data.read(UInt16.self, at: 2),
      let id = data.read(UInt32.self, at: 4),
      let errorCode = data.read(UInt32.self, at: 8),
      let totalSize = data.read(UInt32.self, at: 12),
      let dataSize = data.read(UInt32.self, at: 16) else {
      
      return nil
    }
    
    self.init(type: HotlineTransactionType(rawValue: type) ?? .unknown, flags: flags, isReply: isReply, id: id, errorCode: errorCode, totalSize: totalSize, dataSize: dataSize)
  }
  
  // Classic transactions tolerate a short list. Negotiated operations can insist
  // on a complete one, even when the broken field is one we don't recognize.
  var completeFields = true

  mutating func decodeFields(from data: [UInt8]) {
    let list = Self.fieldList(in: data)
    self.completeFields = list.complete
    self.fields.append(contentsOf: list.fields)
  }

  /// The fields in a list of them, as transactions and the records in them have it: a count, then
  /// for each its type, size and bytes. Fields of types this doesn't know are skipped.
  ///
  /// It's read in one pass, and only as far as the bytes go, however many the count says, so the
  /// time it takes only grows with the bytes.
  static func fields(in bytes: [UInt8]) -> [HotlineTransactionField] {
    self.fieldList(in: bytes).fields
  }

  static func fieldList(in bytes: [UInt8]) -> (fields: [HotlineTransactionField], complete: Bool) {
    guard bytes.count >= 2 else {
      return ([], false)
    }
    let count = Int(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
    var fields: [HotlineTransactionField] = []
    fields.reserveCapacity(min(count, (bytes.count - 2) / 4))
    var offset = 2
    for _ in 0..<count {
      guard offset + 4 <= bytes.count else {
        return (fields, false)
      }
      let type = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
      let size = UInt16(bytes[offset + 2]) << 8 | UInt16(bytes[offset + 3])
      let start = offset + 4
      let end = start + Int(size)
      guard end <= bytes.count else {
        return (fields, false)
      }
      offset = end
      if let fieldType = HotlineTransactionFieldType(rawValue: type) {
        fields.append(HotlineTransactionField(type: fieldType, dataSize: size, data: Array(bytes[start..<end])))
      }
    }
    return (fields, offset == bytes.count)
  }
  
  init(type: HotlineTransactionType, flags: UInt8, isReply: UInt8, id: UInt32, errorCode: UInt32, totalSize: UInt32, dataSize: UInt32) {
    self.type = type
    self.flags = flags
    self.isReply = isReply
    self.id = id
    self.errorCode = errorCode
    self.totalSize = totalSize
    self.dataSize = dataSize
  }
  
  mutating func setFieldUInt8(type: HotlineTransactionFieldType, val: UInt8) {
    self.fields.append(HotlineTransactionField(type: type, val: val))
  }
  
  mutating func setFieldUInt16(type: HotlineTransactionFieldType, val: UInt16) {
    self.fields.append(HotlineTransactionField(type: type, val: val))
  }
  
  mutating func setFieldUInt32(type: HotlineTransactionFieldType, val: UInt32) {
    self.fields.append(HotlineTransactionField(type: type, val: val))
  }
  
  mutating func setFieldUInt64(type: HotlineTransactionFieldType, val: UInt64) {
    self.fields.append(HotlineTransactionField(type: type, val: val))
  }
  
  mutating func setFieldEncodedString(type: HotlineTransactionFieldType, val: String) {
    self.fields.append(HotlineTransactionField(type: type, string: val, encrypt: true))
  }
  
  mutating func setFieldString(type: HotlineTransactionFieldType, val: String, encoding: String.Encoding = .utf8) {
    self.fields.append(HotlineTransactionField(type: type, string: val, encoding: encoding, encrypt: false))
  }

  /// Adds text in `encoding`, which is honored, unlike `setFieldString`'s, which is always UTF-8.
  mutating func setFieldText(type: HotlineTransactionFieldType, val: String, encoding: HotlineTextEncoding) {
    self.fields.append(HotlineTransactionField(type: type, text: val, encoding: encoding))
  }
  
  /// Adds a path, or throws `tooLong` for one the protocol can't say, rather than a different one.
  mutating func setFieldPath(type: HotlineTransactionFieldType, val: [String], fileEncoding: String.Encoding? = nil) throws {
    guard let field = HotlineTransactionField(type: type, pathComponents: val, fileEncoding: fileEncoding) else {
      throw HotlineClientError.tooLong
    }
    self.fields.append(field)
  }

  mutating func setFieldData(type: HotlineTransactionFieldType, val: Data) {
    // Cut short, rather than crash, past what a field holds.
    let bytes = [UInt8](val.prefix(HotlineTransactionField.maximumDataSize))
    self.fields.append(HotlineTransactionField(type: type, dataSize: UInt16(bytes.count), data: bytes))
  }
  
  // MARK: - Subscript support for typed field access
  // Replaces any existing field with the same type, or removes the field if value is set to nil
  private mutating func replaceField(type: HotlineTransactionFieldType, with field: HotlineTransactionField?) {
    // Remove existing fields of this type
    self.fields.removeAll { $0.type == type }
    // Append new field if provided
    if let field = field {
      self.fields.append(field)
    }
  }

  // UInt8
  subscript(_ type: HotlineTransactionFieldType) -> UInt8? {
    get { self.getField(type: type)?.getUInt8() }
    set {
      if let v = newValue {
        self.replaceField(type: type, with: HotlineTransactionField(type: type, val: v))
      } else {
        self.replaceField(type: type, with: nil)
      }
    }
  }

  // UInt16
  subscript(_ type: HotlineTransactionFieldType) -> UInt16? {
    get { self.getField(type: type)?.getUInt16() }
    set {
      if let v = newValue {
        self.replaceField(type: type, with: HotlineTransactionField(type: type, val: v))
      } else {
        self.replaceField(type: type, with: nil)
      }
    }
  }

  // UInt32
  subscript(_ type: HotlineTransactionFieldType) -> UInt32? {
    get { self.getField(type: type)?.getUInt32() }
    set {
      if let v = newValue {
        self.replaceField(type: type, with: HotlineTransactionField(type: type, val: v))
      } else {
        self.replaceField(type: type, with: nil)
      }
    }
  }

  // UInt64
  subscript(_ type: HotlineTransactionFieldType) -> UInt64? {
    get { self.getField(type: type)?.getUInt64() }
    set {
      if let v = newValue {
        self.replaceField(type: type, with: HotlineTransactionField(type: type, val: v))
      } else {
        self.replaceField(type: type, with: nil)
      }
    }
  }

  // String (plain, not obfuscated)
  subscript(_ type: HotlineTransactionFieldType) -> String? {
    get { self.getField(type: type)?.getString() }
    set {
      if let v = newValue {
        self.replaceField(type: type, with: HotlineTransactionField(type: type, string: v, encoding: .utf8, encrypt: false))
      } else {
        self.replaceField(type: type, with: nil)
      }
    }
  }
  
  // [String] path components
//  subscript(path type: HotlineTransactionFieldType) -> [String]? {
//    get {
//      self.getField(type: type)?.getString()
//    }
//    set {
//      if let v = newValue {
//        self.replaceField(type: type, with: HotlineTransactionField(type: type, pathComponents: v))
//      } else {
//        self.replaceField(type: type, with: nil)
//      }
//    }
//  }
  
  // Field list
  subscript(_ type: HotlineTransactionFieldType) -> [HotlineTransactionField]? {
    get { self.fields.filter { $0.type == type } }
    set {
      // Remove existing fields of this type
      self.fields.removeAll { $0.type == type }
      
      if let v = newValue {
        self.fields.append(contentsOf: v)
      }
    }
  }
  
  // Field
  subscript(_ type: HotlineTransactionFieldType) -> HotlineTransactionField? {
    get { self.fields.first { $0.type == type } }
    set { self.replaceField(type: type, with: newValue) }
  }
  
  
  func getField(type: HotlineTransactionFieldType) -> HotlineTransactionField? {
    return self.fields.first { p in
      p.type == type
    }
  }
  
  func getFieldList(type: HotlineTransactionFieldType) -> [HotlineTransactionField] {
    return self.fields.filter { p in
      p.type == type
    }
  }

  /// A transfer's size, four bytes, as its forks' sizes are, or nil for none, or for one too big to
  /// be a transfer's.
  var transferSize: UInt32? {
    self.getField(type: .transferSize)?.getInteger().flatMap { UInt32(exactly: $0) }
  }
  
  func encoded() -> [UInt8] {
    var data: [UInt8] = []
    data.append(0)
    data.append(self.isReply)
    data.append(self.isReply == 1 ? HotlineTransactionType.reply.rawValue : self.type.rawValue, endian: .big)
    data.append(self.id, endian: .big)
    data.append(self.errorCode, endian: .big)

    if self.fields.count > 0 {
      // No more fields than the count can say.
      let fields = self.fields.prefix(Int(UInt16.max))
      var fieldData: [UInt8] = []
      fieldData.append(UInt16(fields.count), endian: .big)
      for f in fields {
        fieldData.append(f.type.rawValue, endian: .big)
        fieldData.append(f.dataSize, endian: .big)
        fieldData.append(contentsOf: f.data)
      }

      data.append(UInt32(fieldData.count), endian: .big)
      data.append(UInt32(fieldData.count), endian: .big)
      data.append(contentsOf: fieldData)
    }
    else {
      data.append(UInt32(2), endian: .big)
      data.append(UInt32(2), endian: .big)
      data.append(UInt16(0), endian: .big)
    }
    return data
  }
}

// MARK: - NetSocket Protocol Conformance

extension HotlineTransaction: NetSocketEncodable {
  func encode(endian: Endian) throws -> Data {
    return Data(self.encoded())
  }
}

extension HotlineTransaction: NetSocketDecodable {
  /// Decode a Hotline transaction directly from the socket stream
  ///
  /// Reads the 20-byte header, then reads and decodes the variable-length body with fields.
  init(from socket: NetSocket, endian: Endian) async throws {
    // Read 20-byte header
    let flags = try await socket.read(UInt8.self)
    let isReply = try await socket.read(UInt8.self)
    let typeRaw = try await socket.read(UInt16.self, endian: endian)
    let id = try await socket.read(UInt32.self, endian: endian)
    let errorCode = try await socket.read(UInt32.self, endian: endian)
    let totalSize = try await socket.read(UInt32.self, endian: endian)
    let dataSize = try await socket.read(UInt32.self, endian: endian)

    // Initialize with header data
    self.flags = flags
    self.isReply = isReply
    self.type = HotlineTransactionType(rawValue: typeRaw) ?? .unknown
    self.id = id
    self.errorCode = errorCode
    self.totalSize = totalSize
    self.dataSize = dataSize
    self.fields = []

    // Read body if present
    guard dataSize > 0 else { return }

    let bodyData = try await socket.read(Int(dataSize))
    self.decodeFields(from: [UInt8](bodyData))
  }
}

enum HotlineTransactionFieldType: UInt16 {
  case errorText = 100 // String
  case data = 101 // String
  case userName = 102 // String
  case userID = 103 // Integer
  case userIconID = 104 // Integer
  case userLogin = 105 // Encoded string
  case userPassword = 106 // Encoded string
  case referenceNumber = 107 // Integer
  case transferSize = 108 // Integer
  case chatOptions = 109 // Integer
  case userAccess = 110 // 64-bit integer?
  case userAlias = 111 // ???
  case userFlags = 112 // Integer
  case options = 113 // 32-bit integer?
  case chatID = 114 // Integer
  case chatSubject = 115 // String
  case waitingCount = 116 // Integer
  case serverAgreement = 150 // ???
  case serverBanner = 151 // Data?
  case serverBannerType = 152 // Integer
  case serverBannerURL = 153 // String
  case noServerAgreement = 154 // Integer
  case versionNumber = 160 // Integer
  case communityBannerID = 161 // Integer
  case serverName = 162 // String
  case fileNameWithInfo = 200 // Data { type: 4, creator: 4, file size: 4, reserved: 4, name script: 2, name size: 2, name data: size }
  case fileName = 201 // String
  case filePath = 202 // Path
  case fileResumeData = 203 // Data { 'RFLT', version: 2, reserved: 34, fork count: 2, forks: { type: 4, offset: 4, reserved: 4, reserved: 4 } }
  case fileTransferOptions = 204 // Integer
  case fileTypeString = 205 // String
  case fileCreatorString = 206 // String
  case fileSize = 207 // Integer
  case fileCreateDate = 208
  case fileModifyDate = 209
  case fileComment = 210 // Integer
  case fileNewName = 211 // String
  case fileNewPath = 212 // Path
  case fileType = 213 // Integer
  case quotingMessage = 214 // String?
  case automaticResponse = 215 // String
  case folderItemCount = 220 // Integer
  case userNameWithInfo = 300 // Data { user id: 2, icon id: 2, user flags: 2, user name size: 2, user name: size }
  case newsCategoryGUID = 319 // Data?
  case newsCategoryListData = 320 // Data { type: 1 (1 = folder, 10 = category, 255 = other), category name: rest }
  case newsArticleListData = 321 // Data
  case newsCategoryName = 322 // String
  case newsCategoryListData15 = 323 // Data
  case newsPath = 325 // Data
  case newsArticleID = 326 // Integer
  case newsArticleDataFlavor = 327 // String
  case newsArticleTitle = 328 // String
  case newsArticlePoster = 329 // String
  case newsArticleDate = 330 // Data { year: 2, ms: 2, secs: 4 }
  case newsArticlePrevious = 331 // Integer
  case newsArticleNext = 332 // Integer
  case newsArticleData = 333 // Data
  case newsArticleFlags = 334 // Integer
  case newsArticleParentArticle = 335 // Integer
  case newsArticleFirstChildArticle = 336 // Integer
  case newsArticleRecursiveDelete = 337 // Integer
  case capabilities = 496
  case fileSize64 = 497
  case fileSearchResult = 1072
  case fileSearchError = 1073
  // This app's own, in a block no classic server, nor any extension of the protocol we know of, uses.
  case serverFeatures = 0x4801 // Integer: HotlineServerFeatures, in a login's reply
  case banLength = 0x4802 // Integer: seconds a temporary ban lasts, for a server that says it takes it
}

enum HotlineTransactionType: UInt16 {
  case reply = 0
  case error = 100
  case getMessageBoard = 101
  case newMessage = 102  // Server
  case oldPostNews = 103
  case serverMessage = 104 // Server
  case sendChat = 105
  case chatMessage = 106 // Server
  case login = 107
  case sendInstantMessage = 108
  case showAgreement = 109  // Server
  case disconnectUser = 110
  case disconnectMessage = 111 // Server
  case inviteToNewChat = 112
  case inviteToChat = 113 // Server
  case rejectChatInvite = 114
  case joinChat = 115
  case leaveChat = 116
  case notifyChatOfUserChange = 117 // Server
  case notifyChatOfUserDelete = 118 // Server
  case notifyChatSubject = 119 // Server
  case setChatSubject = 120
  case agreed = 121
  case serverBanner = 122 // Server
  case getFileNameList = 200
  case downloadFile = 202
  case uploadFile = 203
  case deleteFile = 204
  case newFolder = 205
  case getFileInfo = 206
  case setFileInfo = 207
  case moveFile = 208
  case makeFileAlias = 209
  case downloadFolder = 210
  case downloadInfo = 211 // Server
  case downloadBanner = 212
  case uploadFolder = 213
  case killDownload = 214
  case getNewsFile = 294
  case postNews = 295
  case receiveNewsFile = 296 // Server
  case getUserNameList = 300
  case notifyOfUserChange = 301 // Server
  case notifyOfUserDelete = 302 // Server
  case getClientInfoText = 303
  case setClientUserInfo = 304
  case getAccounts = 348
  case updateUser = 349
  case newUser = 350
  case deleteUser = 351
  case getUser = 352
  case setUser = 353
  case userAccess = 354 // Server
  case userBroadcast = 355 // Client & Server
  case getNewsCategoryNameList = 370
  case getNewsArticleNameList = 371
  case deleteNewsItem = 380
  case newNewsFolder = 381
  case newNewsCategory = 382
  case getNewsArticleData = 400
  case postNewsArticle = 410
  case deleteNewsArticle = 411
  case connectionKeepAlive = 500
  case searchFiles = 1030

  case unknown = 15000
}

// MARK: - NetSocketDecodable Conformance
//
//extension HotlineTrackerServer: NetSocketDecodable {
//  /// Decode a tracker server entry directly from the socket stream
//  ///
//  /// Wire format:
//  /// - IP address: 4 bytes (individual octets)
//  /// - Port: UInt16 (big-endian)
//  /// - User count: UInt16 (big-endian)
//  /// - Unused: 2 bytes
//  /// - Server name: Pascal string (1-byte length + data)
//  /// - Server description: Pascal string (1-byte length + data)
//  init(from socket: NetSocket, endian: Endian) async throws {
//    // Read IP address (4 individual bytes)
//    let ip1 = try await socket.read(UInt8.self)
//    let ip2 = try await socket.read(UInt8.self)
//    let ip3 = try await socket.read(UInt8.self)
//    let ip4 = try await socket.read(UInt8.self)
//    self.address = "\(ip1).\(ip2).\(ip3).\(ip4)"
//
//    // Read port and user count (big-endian)
//    self.port = try await socket.read(UInt16.self, endian: endian)
//    self.users = try await socket.read(UInt16.self, endian: endian)
//
//    // Skip 2 unused bytes
//    _ = try await socket.read(2)
//
//    // Read pascal strings (auto-detects encoding)
//    self.name = try await socket.readPascalString()
//    self.description = try await socket.readPascalString()
//  }
//}
