#if os(macOS)
import CommonCrypto
import Foundation
import Security

/// An account people can log in to a server with.
public struct HotlineServerAccount: Sendable, Equatable, Identifiable {
  /// What's typed to log in. Accounts are told apart by its `key`, whatever its case.
  public var login: String
  /// The name it shows, as in the server's list of accounts.
  public var name: String
  public var access: HotlineUserAccessOptions
  /// Its password, kept only as a hash, or nil when it has none.
  public var password: HotlineServerPassword?

  public var id: String { Self.key(for: self.login) }

  /// Whether it's the guest account: not anyone's, but what guests, people without an account of
  /// their own, can do.
  public var isGuests: Bool {
    self.id == Self.key(for: HotlineServer.guestLogin)
  }

  /// What tells logins apart: the same however it's typed, in any case, with accents typed on
  /// their own, or with letters that are the same but for how they're encoded, like the Kelvin
  /// sign and a K. Everything that matches logins, the database included, matches by this.
  public static func key(for login: String) -> String {
    login.precomposedStringWithCompatibilityMapping.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
  }

  public init(login: String, name: String, access: HotlineUserAccessOptions, password: HotlineServerPassword? = nil) {
    self.login = login
    self.name = name
    self.access = access
    self.password = password
  }

  /// Whether it can manage other accounts, which a server always keeps at least one of.
  public var managesAccounts: Bool {
    self.access.contains(.canModifyUsers)
  }

  /// Whether people logged in with it show as admins, as on other servers: those who can
  /// disconnect people.
  public var showsAsAdmin: Bool {
    self.access.contains(.canDisconnectUsers)
  }
}

extension HotlineUserAccessOptions {
  /// What guests can do, as Hotline 1.9.2 had it.
  public static let guest = HotlineUserAccessOptions.defaultAccess

  /// Everything there is.
  public static let admin: HotlineUserAccessOptions = (0...40).reduce(into: []) { all, index in
    all.insert(HotlineUserAccessOptions(rawValue: 1 << HotlineUserAccessOptions.accessIndexToBit(index)))
  }
}

/// A password as a server keeps it: a salted PBKDF2-SHA256 hash, never the password itself.
public struct HotlineServerPassword: Sendable, Equatable, Codable {
  public let salt: Data
  public let hash: Data
  public let iterations: Int

  /// Enough rounds to make guessing slow, while a login still takes only a moment.
  public static let defaultIterations = 120_000
  /// The longest a password can be, in bytes of UTF-8. Longer ones are turned away before they're
  /// hashed, as hashing one takes longer the longer it is.
  public static let maximumLength = 256

  /// The rounds a password's hash can have been made with, to be checked: no fewer than makes
  /// guessing slow, and not so many that checking one holds a login up for long.
  public static let iterationsAllowed = 1_000...10_000_000

  /// The hash of a new password, with a new salt.
  public init(_ password: String, iterations: Int = Self.defaultIterations) {
    var random = SystemRandomNumberGenerator()
    let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &random) })
    self.salt = salt
    self.iterations = iterations
    self.hash = Self.derive(password, salt: salt, iterations: iterations) ?? Data()
  }

  public init(salt: Data, hash: Data, iterations: Int) {
    self.salt = salt
    self.hash = hash
    self.iterations = iterations
  }

  /// Whether it's one that can be checked: its rounds, salt and hash all as a hash of this kind
  /// has them. One read from somewhere it was changed, as an imported database, may not be.
  public var isWellFormed: Bool {
    Self.iterationsAllowed.contains(self.iterations) && (8...64).contains(self.salt.count) && self.hash.count == 32
  }

  /// Whether `password` is this one, compared in constant time. Never for one that isn't well
  /// formed.
  public func matches(_ password: String) -> Bool {
    guard self.isWellFormed, let candidate = Self.derive(password, salt: self.salt, iterations: self.iterations),
          candidate.count == self.hash.count else {
      return false
    }
    var difference: UInt8 = 0
    for (a, b) in zip(candidate, self.hash) {
      difference |= a ^ b
    }
    return difference == 0
  }

  /// The hash, or nil if it couldn't be made, which it can't with no salt or rounds.
  private static func derive(_ password: String, salt: Data, iterations: Int) -> Data? {
    guard !salt.isEmpty, iterations > 0 else {
      return nil
    }
    let passwordBytes = Array(password.utf8)
    var derived = [UInt8](repeating: 0, count: 32)
    let status = salt.withUnsafeBytes { saltBytes in
      CCKeyDerivationPBKDF(
        CCPBKDFAlgorithm(kCCPBKDF2),
        passwordBytes.map { CChar(bitPattern: $0) }, passwordBytes.count,
        saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(clamping: iterations),
        &derived, derived.count
      )
    }
    return status == kCCSuccess ? Data(derived) : nil
  }
}
#endif
