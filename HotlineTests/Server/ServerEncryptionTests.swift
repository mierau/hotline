import CryptoKit
import Foundation
import NetSocket
import Security
import Testing
@testable import Hotline

/// Encrypted connections: the server's own key and certificate, and how Hotline trusts them.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerEncryptionTests {
  @Test func theCertificateIsOneSecurityReadsWithTheKeptKey() async throws {
    try await withIdentity { folder, label, identity in
      let certificate = try #require(SecCertificateCreateWithData(nil, identity.certificate as CFData))
      #expect(SecCertificateCopySubjectSummary(certificate) as String? == "The Rusty Modem")
      #expect(try Self.publicKey(of: certificate) == Self.keptKey(in: folder).publicKey.x963Representation)

      var paired: SecCertificate?
      #expect(SecIdentityCopyCertificate(identity.identity, &paired) == errSecSuccess)
      #expect(paired.map { SecCertificateCopyData($0) as Data } == identity.certificate)

      // The PEM files are the same ones, for whatever else wants them.
      let pem = try String(contentsOf: folder.appending(component: "Certificate.pem"), encoding: .utf8)
      #expect(pem.hasPrefix("-----BEGIN CERTIFICATE-----"))
      #expect(Data(base64Encoded: pem.split(separator: "\n").dropFirst().dropLast().joined()) == identity.certificate)

      // A rename signs it again with the same key.
      let renamed = try HotlineServerIdentity.load(from: folder, name: "Renamed", label: label)
      let renamedCertificate = try #require(SecCertificateCreateWithData(nil, renamed.certificate as CFData))
      #expect(SecCertificateCopySubjectSummary(renamedCertificate) as String? == "Renamed")
      #expect(try Self.publicKey(of: renamedCertificate) == Self.keptKey(in: folder).publicKey.x963Representation)
    }
  }

  @Test func theKeychainsCopyIsPutBackFromTheFolder() async throws {
    try await withIdentity { folder, label, identity in
      HotlineServerIdentity.removeFromKeychain(label: label)
      let restored = try HotlineServerIdentity.load(from: folder, name: "The Rusty Modem", label: label)
      var certificate: SecCertificate?
      #expect(SecIdentityCopyCertificate(restored.identity, &certificate) == errSecSuccess)
      #expect(try Self.publicKey(of: try #require(certificate)) == Self.keptKey(in: folder).publicKey.x963Representation)
    }
  }

  @Test func theCertificateCanBeShownBeforeTheServersEverBeenOn() throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Hotline Identity \(UUID())")
    let label = "Hotline Identity \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: folder)
    }
    let shown = try HotlineServerIdentity.certificate(in: folder, name: "The Rusty Modem")
    let certificate = try #require(SecCertificateCreateWithData(nil, shown as CFData))
    #expect(SecCertificateCopySubjectSummary(certificate) as String? == "The Rusty Modem")

    // The identity the server starts with, later, has the same key.
    let identity = try HotlineServerIdentity.load(from: folder, name: "The Rusty Modem", label: label)
    let started = try #require(SecCertificateCreateWithData(nil, identity.certificate as CFData))
    #expect(try Self.publicKey(of: started) == Self.publicKey(of: certificate))
  }

  @Test func encryptedConnectionsAreTrustedFirstThenKnownEvenAfterARename() async throws {
    try await withIdentity { folder, label, identity in
      let local = try await LocalServer.start(identity: identity)
      defer { Task { await local.stop() } }
      let trust = ServerTrust(fileURL: nil)

      let (first, handshake) = try await Self.connectEncrypted(to: local, trust: trust)
      #expect(handshake.outcome == .first)
      #expect(handshake.version != nil)
      #expect(await local.server.people().first?.isEncrypted == true)
      #expect(try await first.client.getUserList().map(\.name) == ["Tester"])
      await first.disconnect()

      // Renamed, the certificate's signed again with the same key, which is what Hotline knows.
      try await local.server.update(identity: try HotlineServerIdentity.load(from: folder, name: "Renamed", label: label))
      let (second, again) = try await Self.connectEncrypted(to: local, trust: trust)
      #expect(again.outcome == .known)
      #expect(again.certificate?.name == "Renamed")
      await second.disconnect()
    }
  }

  @Test func encryptedOnlyServersTurnPlainConnectionsAwayBeforeAPassword() async throws {
    try await withIdentity { _, _, identity in
      let local = try await LocalServer.start(identity: identity) { $0.encryption.isRequired = true }
      defer { Task { await local.stop() } }
      #expect(await local.server.status.refusesUnencrypted)

      let plain = try await RawClient.connect(to: local.port)
      #expect(try await plain.handshake() == 1)
      #expect(await plain.isClosed())

      let (encrypted, _) = try await Self.connectEncrypted(to: local, trust: ServerTrust(fileURL: nil))
      #expect(try await encrypted.client.getUserList().count == 1)
      await encrypted.disconnect()
    }
  }

  // MARK: -

  /// A fresh identity in a folder of its own, labeled for this test alone, and gone afterwards.
  @Test func everyoneOnASecureConnectionIsWrittenUTF8() async throws {
    try await withIdentity { _, _, identity in
      let local = try await LocalServer.start(identity: identity)
      defer { Task { await local.stop() } }
      // Classic clients can't make secure connections, so one that says it's 1.9 isn't one.
      let tls = ServerTrust.inspection(address: "127.0.0.1", handshake: ServerTrust.Handshake())
      let modern = RawClient(socket: try await NetSocket.connect(host: "127.0.0.1", port: local.configuration.encryption.port, tls: tls))
      _ = try await modern.handshake()
      _ = try await modern.logIn(version: 190, name: "Modern")
      var agreed = await modern.transaction(.agreed)
      agreed.setFieldText(type: .userName, val: "Modern", encoding: .utf8)
      _ = try await modern.request(agreed)
      defer { Task { await modern.close() } }

      let ada = try await local.connect(name: "Ada")
      defer { Task { await ada.disconnect() } }
      try await ada.client.sendChat("こんにちは 🎉")
      #expect(try await modern.nextChatLine() == Array("\r          Ada:  こんにちは 🎉".utf8))
    }
  }

  @Test func encryptedDownloadsWaitForTheirClientToClose() async throws {
    try await withIdentity { _, _, identity in
      let shared = try SharedFolder()
      let body = await ServerTransfersTests.bytes(5_000)
      try shared.file("Photo.jpg", data: body)
      let local = try await LocalServer.start(identity: identity) { $0.files.isOn = true }
      defer { Task { await local.stop() } }
      await local.server.share(try shared.share())
      let guest = try await local.connect()
      defer { Task { await guest.disconnect() } }

      // Over TLS, the server holds on until the client has it all and closes, as Network could
      // otherwise end the connection before it had sent the last of it.
      let first = try #require(try await guest.client.downloadFile(name: "Photo.jpg", path: [], preview: true))
      let secure = try await ServerTransfersTests.transfer(first.referenceNumber, on: local, encrypted: true)
      #expect(try await secure.read(body.count) == body)
      await #expect(throws: CancellationError.self) {
        try await HotlineServer.within(.milliseconds(300)) {
          try await secure.read(1)
        }
      }
      await secure.close()
      await ServerTransfersTests.settled(local)
      #expect(await local.server.running.isEmpty)

      // Without TLS, it ends as soon as it's sent it all, as classic servers do.
      let second = try #require(try await guest.client.downloadFile(name: "Photo.jpg", path: [], preview: true))
      let plain = try await ServerTransfersTests.transfer(second.referenceNumber, on: local)
      #expect(try await plain.read(body.count) == body)
      await #expect(throws: NetSocketError.self) {
        try await HotlineServer.within(.seconds(5)) {
          try await plain.read(1)
        }
      }
    }
  }

  private func withIdentity(_ body: (URL, String, HotlineServerTLSIdentity) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Identity-\(UUID())")
    let label = "Hotline Server Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: folder)
    }
    try await body(folder, label, try HotlineServerIdentity.load(from: folder, name: "The Rusty Modem", label: label))
  }

  /// Connects over TLS as Hotline does: trusting the server's certificate the first time, and
  /// keeping it once the server's answered as a Hotline server.
  private static func connectEncrypted(to local: LocalServer, trust: ServerTrust) async throws -> (TestClient, ServerTrust.Handshake) {
    let handshake = ServerTrust.Handshake()
    let port = Int(local.port)
    let tlsPort = Int(local.configuration.encryption.port)
    let client = try await HotlineClient.connect(
      host: "127.0.0.1", port: UInt16(tlsPort),
      tls: trust.policy(address: "127.0.0.1", port: port, tlsPort: tlsPort, handshake: handshake),
      connectTimeout: 5,
      login: HotlineLogin(login: "", password: "", username: "Tester", iconID: 128),
      willLogIn: { trust.confirm(handshake, address: "127.0.0.1", port: port, tlsPort: tlsPort) }
    )
    return (await TestClient(client: client), handshake)
  }

  private static func keptKey(in folder: URL) throws -> P256.Signing.PrivateKey {
    try P256.Signing.PrivateKey(pemRepresentation: String(contentsOf: folder.appending(component: "Key.pem"), encoding: .utf8))
  }

  private static func publicKey(of certificate: SecCertificate) throws -> Data {
    let key = try #require(SecCertificateCopyKey(certificate))
    return try #require(SecKeyCopyExternalRepresentation(key, nil) as Data?)
  }
}
