#if os(macOS)
import CryptoKit
import Foundation
import Security

/// The key and certificate a server takes encrypted connections with.
///
/// The key is made once and kept for good in the server's `Identity` folder, as `Key.pem`, beside
/// `Certificate.pem`, in the PEM files other servers, like Mobius, take too. Hotline's client
/// remembers a server by its key, so the certificate can be signed again whenever it's needed, as
/// when the server's renamed, and clients go on trusting it. Network framework only takes an
/// identity from the keychain, so a copy of both goes in the data protection keychain, which never
/// asks for a password, and is put back from the folder whenever it's missing, as on a new Mac.
public enum HotlineServerIdentity {
  public enum Failure: Error, Equatable {
    case keychain(OSStatus)
    /// The keychain had the key and certificate, but wouldn't pair them.
    case noIdentity
  }

  /// The identity for the server in `folder`, named `name`, making its key the first time.
  ///
  /// - Parameter label: What its copy in the keychain is labeled, which a test changes so it
  ///   doesn't touch the app's.
  public static func load(from folder: URL, name: String, label: String = "Hotline Server") throws -> HotlineServerTLSIdentity {
    let (key, certificate) = try self.signed(in: folder, name: name)
    return HotlineServerTLSIdentity(identity: try self.keychainIdentity(key: key, certificate: certificate, label: label), certificate: certificate)
  }

  /// The certificate for the server in `folder`, named `name`, as it's shown, in DER, making its
  /// key the first time, as for showing it before the server's ever been on. The keychain isn't
  /// touched: the server's own identity is made from the same key when it starts.
  public static func certificate(in folder: URL, name: String) throws -> Data {
    try self.signed(in: folder, name: name).certificate
  }

  /// The key in `folder`, made the first time, and a certificate for it, signed again each time,
  /// so it always has the server's name and a long while to run, kept beside it.
  private static func signed(in folder: URL, name: String) throws -> (key: P256.Signing.PrivateKey, certificate: Data) {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let keyURL = folder.appending(component: "Key.pem")
    let certificateURL = folder.appending(component: "Certificate.pem")

    let key: P256.Signing.PrivateKey
    if let pem = try? String(contentsOf: keyURL, encoding: .utf8), let saved = try? P256.Signing.PrivateKey(pemRepresentation: pem) {
      key = saved
    } else {
      key = P256.Signing.PrivateKey()
      try Data(key.pemRepresentation.utf8).write(to: keyURL, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path(percentEncoded: false))
    }

    let certificate = try self.certificate(for: key, commonName: name)
    try Data(self.pem(certificate, label: "CERTIFICATE").utf8).write(to: certificateURL, options: .atomic)
    return (key, certificate)
  }

  /// Takes the keychain's copy away, as when a server's deleted, or a test is done.
  public static func removeFromKeychain(label: String = "Hotline Server") {
    for itemClass in [kSecClassKey, kSecClassCertificate] {
      SecItemDelete([
        kSecClass: itemClass,
        kSecAttrLabel: label,
        kSecUseDataProtectionKeychain: true,
      ] as CFDictionary)
    }
  }

  // MARK: - Certificates

  /// A self-signed certificate for `key`: X.509 version 3, ECDSA with SHA-256, for TLS servers.
  static func certificate(for key: P256.Signing.PrivateKey, commonName: String, now: Date = .now) throws -> Data {
    let name = DER.sequence([DER.set([DER.sequence([DER.objectIdentifier([2, 5, 4, 3]), DER.utf8String(commonName.isEmpty ? "Hotline Server" : commonName)])])])
    let signatureAlgorithm = DER.sequence([DER.objectIdentifier([1, 2, 840, 10045, 4, 3, 2])])

    var serial = [UInt8](repeating: 0, count: 16)
    _ = SecRandomCopyBytes(kSecRandomDefault, serial.count, &serial)
    serial[0] = (serial[0] & 0x7F) | 0x01

    let tbs = DER.sequence([
      DER.contextSpecific(0, [DER.integer([2])]),
      DER.integer(serial),
      signatureAlgorithm,
      name,
      DER.sequence([DER.time(now.addingTimeInterval(-86_400)), DER.time(now.addingTimeInterval(2 * 365 * 86_400))]),
      name,
      DER.sequence([
        DER.sequence([DER.objectIdentifier([1, 2, 840, 10045, 2, 1]), DER.objectIdentifier([1, 2, 840, 10045, 3, 1, 7])]),
        DER.bitString(Array(key.publicKey.x963Representation)),
      ]),
      DER.contextSpecific(3, [DER.sequence([
        // Not an authority.
        DER.sequence([DER.objectIdentifier([2, 5, 29, 19]), DER.boolean(true), DER.octetString(DER.sequence([]))]),
        // For signing, as TLS with an EC key does.
        DER.sequence([DER.objectIdentifier([2, 5, 29, 15]), DER.boolean(true), DER.octetString(DER.bitString([0x80], unusedBits: 7))]),
        // For TLS servers.
        DER.sequence([DER.objectIdentifier([2, 5, 29, 37]), DER.octetString(DER.sequence([DER.objectIdentifier([1, 3, 6, 1, 5, 5, 7, 3, 1])]))]),
      ])]),
    ])

    let signature = try key.signature(for: Data(tbs))
    return Data(DER.sequence([tbs, signatureAlgorithm, DER.bitString(Array(signature.derRepresentation))]))
  }

  static func pem(_ der: Data, label: String) -> String {
    let lines = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    return "-----BEGIN \(label)-----\n\(lines)\n-----END \(label)-----\n"
  }

  // MARK: - Keychain

  /// The key and certificate as an identity, from the keychain, put there fresh.
  private static func keychainIdentity(key: P256.Signing.PrivateKey, certificate: Data, label: String) throws -> SecIdentity {
    self.removeFromKeychain(label: label)

    var error: Unmanaged<CFError>?
    guard let secKey = SecKeyCreateWithData(key.x963Representation as CFData, [
      kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeyClass: kSecAttrKeyClassPrivate,
      kSecAttrKeySizeInBits: 256,
    ] as CFDictionary, &error) else {
      throw error?.takeRetainedValue() ?? Failure.noIdentity
    }
    guard let secCertificate = SecCertificateCreateWithData(nil, certificate as CFData) else {
      throw Failure.noIdentity
    }

    let addedKey = SecItemAdd([
      kSecClass: kSecClassKey,
      kSecValueRef: secKey,
      kSecAttrLabel: label,
      kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
      kSecUseDataProtectionKeychain: true,
    ] as CFDictionary, nil)
    guard addedKey == errSecSuccess || addedKey == errSecDuplicateItem else {
      throw Failure.keychain(addedKey)
    }
    let addedCertificate = SecItemAdd([
      kSecClass: kSecClassCertificate,
      kSecValueRef: secCertificate,
      kSecAttrLabel: label,
      kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
      kSecUseDataProtectionKeychain: true,
    ] as CFDictionary, nil)
    guard addedCertificate == errSecSuccess || addedCertificate == errSecDuplicateItem else {
      throw Failure.keychain(addedCertificate)
    }

    var found: CFTypeRef?
    let status = SecItemCopyMatching([
      kSecClass: kSecClassIdentity,
      kSecMatchLimit: kSecMatchLimitAll,
      kSecReturnRef: true,
      kSecUseDataProtectionKeychain: true,
    ] as CFDictionary, &found)
    guard status == errSecSuccess, let identities = found as? [SecIdentity] else {
      throw status == errSecItemNotFound ? Failure.noIdentity : Failure.keychain(status)
    }
    for identity in identities {
      var candidate: SecCertificate?
      if SecIdentityCopyCertificate(identity, &candidate) == errSecSuccess, let candidate, SecCertificateCopyData(candidate) as Data == certificate {
        return identity
      }
    }
    throw Failure.noIdentity
  }
}

/// Just enough DER to write a certificate.
enum DER {
  static func sequence(_ elements: [[UInt8]]) -> [UInt8] {
    self.element(0x30, elements.flatMap { $0 })
  }

  static func set(_ elements: [[UInt8]]) -> [UInt8] {
    self.element(0x31, elements.flatMap { $0 })
  }

  /// `[number] EXPLICIT`, wrapping what's inside.
  static func contextSpecific(_ number: UInt8, _ elements: [[UInt8]]) -> [UInt8] {
    self.element(0xA0 | number, elements.flatMap { $0 })
  }

  /// A non-negative integer from its big-endian bytes.
  static func integer(_ bytes: [UInt8]) -> [UInt8] {
    var value = Array(bytes.drop { $0 == 0 })
    if value.isEmpty {
      value = [0]
    } else if value[0] & 0x80 != 0 {
      value.insert(0, at: 0)
    }
    return self.element(0x02, value)
  }

  static func boolean(_ value: Bool) -> [UInt8] {
    self.element(0x01, [value ? 0xFF : 0x00])
  }

  static func bitString(_ bytes: [UInt8], unusedBits: UInt8 = 0) -> [UInt8] {
    self.element(0x03, [unusedBits] + bytes)
  }

  static func octetString(_ bytes: [UInt8]) -> [UInt8] {
    self.element(0x04, bytes)
  }

  static func utf8String(_ text: String) -> [UInt8] {
    self.element(0x0C, Array(text.utf8))
  }

  static func objectIdentifier(_ arcs: [UInt64]) -> [UInt8] {
    var bytes: [UInt8] = [UInt8(arcs[0] * 40 + arcs[1])]
    for arc in arcs.dropFirst(2) {
      var chunk: [UInt8] = [UInt8(arc & 0x7F)]
      var rest = arc >> 7
      while rest > 0 {
        chunk.insert(UInt8(rest & 0x7F) | 0x80, at: 0)
        rest >>= 7
      }
      bytes += chunk
    }
    return self.element(0x06, bytes)
  }

  /// UTCTime before 2050 and GeneralizedTime from then, as X.509 has it.
  static func time(_ date: Date) -> [UInt8] {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: date).year ?? 2000
    if year < 2050 {
      formatter.dateFormat = "yyMMddHHmmss'Z'"
      return self.element(0x17, Array(formatter.string(from: date).utf8))
    }
    formatter.dateFormat = "yyyyMMddHHmmss'Z'"
    return self.element(0x18, Array(formatter.string(from: date).utf8))
  }

  private static func element(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
    [tag] + self.length(content.count) + content
  }

  private static func length(_ count: Int) -> [UInt8] {
    guard count >= 0x80 else {
      return [UInt8(count)]
    }
    var bytes: [UInt8] = []
    var rest = count
    while rest > 0 {
      bytes.insert(UInt8(rest & 0xFF), at: 0)
      rest >>= 8
    }
    return [0x80 | UInt8(bytes.count)] + bytes
  }
}
#endif
