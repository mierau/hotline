import Darwin
import Foundation
import Network
import NetSocket
import Testing
@testable import Hotline

/// What a security audit of the server found, each as it was found, so it stays fixed: getting in
/// when guests can't, seeing into drop boxes, taking over others' uploads, wearing out the transfer
/// port, and the rest.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ServerAuditTests {
  // MARK: - Logging In

  @Test func noWayOfWritingGuestGetsInWhenGuestsCant() async throws {
    let local = try await LocalServer.start { $0.allowsGuests = false }
    defer { Task { await local.stop() } }
    // In wide letters, which account names match as the same, and with a NUL after it, which a
    // database would stop reading at.
    for login in ["ｇｕｅｓｔ", "ＧＵＥＳＴ", "guest\u{0}", "Guest", ""] {
      let client = try await RawClient.connect(to: local.port)
      _ = try await client.handshake()
      var request = await client.transaction(.login)
      request.fields.append(HotlineServerText.obfuscatedField(.userLogin, login, encoding: .utf8))
      request.fields.append(HotlineServerText.obfuscatedField(.userPassword, "", encoding: .utf8))
      request.setFieldUInt32(type: .versionNumber, val: 190)
      let reply = try await client.request(request)
      #expect(reply.errorCode != 0, "\(login.unicodeScalars.map { String($0.value, radix: 16) })")
      await client.close()
    }
    #expect(await local.server.people().isEmpty)
  }

  @Test func aGuestIsSomeoneWithNoLoginNotSomeoneWhoTypesGuest() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    // No login at all is a guest.
    let guest = try await local.connect(name: "Visitor")
    defer { Task { await guest.disconnect() } }
    // Anything typed is signing in to an account, and there's no account to sign in to by that name.
    for login in ["guest", "Guest", "ｇｕｅｓｔ"] {
      await ServerFilesTests.expect("The login or password is incorrect.") {
        _ = try await local.connect(name: "Typist", login: login, password: "")
      }
    }
  }

  @Test func withoutAGuestAccountGuestsDontComeIn() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    // Only from the database itself, as the server won't delete it.
    try await local.database.deleteAccount(login: "guest")
    await ServerFilesTests.expect("This server doesn't allow guests.") {
      _ = try await local.connect(name: "Visitor")
    }
  }

  @Test func guestsCantBeDeletedOrGivenALoginOrPassword() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    let access = HotlineUserAccessOptions.guest.rawValue

    await ServerFilesTests.expect("Guests can't be deleted. To keep them out, turn off Allow guests in the server's settings.") {
      try await admin.client.deleteUser(login: "guest")
    }
    await ServerFilesTests.expect("Guests can't be given a login or a password.") {
      try await admin.client.setUser(name: "Guest", login: "guest", newLogin: "visitor", password: nil, access: access)
    }
    await ServerFilesTests.expect("Guests can't be given a login or a password.") {
      try await admin.client.setUser(name: "Guest", login: "guest", newLogin: nil, password: "secret", access: access)
    }
    // What they can do still changes, and in another case it's still theirs.
    try await admin.client.setUser(name: "Guest", login: "GUEST", newLogin: nil, password: nil, access: HotlineUserAccessOptions.guest.union(.canUploadFiles).rawValue)
    let guests = try #require(try await local.database.account(login: "guest"))
    #expect(guests.access.contains(.canUploadFiles))
    #expect(guests.password == nil)

    // Nor by the server's host.
    await #expect(throws: HotlineServer.AccountFailure.guestsStay) {
      try await local.server.deleteAccount(login: "guest")
    }
    var renamed = guests
    renamed.login = "visitor"
    await #expect(throws: HotlineServer.AccountFailure.guestsHaveNoLogin) {
      try await local.server.save(renamed, replacing: "guest")
    }
    var locked = guests
    locked.password = HotlineServerPassword("secret")
    await #expect(throws: HotlineServer.AccountFailure.guestsHaveNoLogin) {
      try await local.server.save(locked, replacing: "guest")
    }
    // Guests still come in.
    let visitor = try await local.connect(name: "Visitor")
    await visitor.disconnect()
  }

  @Test func aMissingGuestAccountIsMadeAgainAsTheServerStarts() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    try await local.database.deleteAccount(login: "guest")
    let before = try await local.database.countAccounts()
    // What starting does first.
    try await local.server.prepareAccounts()
    let guests = try #require(try await local.database.account(login: "guest"))
    #expect(guests.access == .guest)
    #expect(guests.password == nil)
    #expect(try await local.database.countAccounts() == before + 1)
  }

  @Test func aBanCantShutOutSomeoneWhoCantBeDisconnected() async throws {
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }
    try await host.client.createUser(name: "Moderator", login: "mod", password: "pw", access: HotlineUserAccessOptions.guest.union(.canDisconnectUsers).rawValue)
    try await host.client.createUser(name: "Protected", login: "vip", password: "pw", access: HotlineUserAccessOptions.guest.union(.cantBeDisconnected).rawValue)
    // Someone protected, and someone who isn't, at one address, and a moderator elsewhere.
    addresses.current = "10.0.0.5"
    let vip = try await local.connect(name: "Protected", login: "vip", password: "pw")
    defer { Task { await vip.disconnect() } }
    let pat = try await local.connect(name: "Pat")
    defer { Task { await pat.disconnect() } }
    addresses.current = "10.0.0.6"
    let mod = try await local.connect(name: "Moderator", login: "mod", password: "pw")
    defer { Task { await mod.disconnect() } }

    let patID = try await local.userID(of: "Pat")
    await ServerFilesTests.expect("Pat can't be banned, because someone else at the same address can't be disconnected.") {
      try await mod.client.disconnectUser(userID: patID, options: .permanentlyBan)
    }
    #expect(!local.server.isBanned("10.0.0.5"))
    #expect(await local.server.people().contains { $0.name == "Protected" })
  }

  // MARK: - Uploads

  @Test func anUploadInProgressCantBeTakenOverByOneNamedInAnotherCase() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    let addresses = TestAddresses()
    let local = try await Self.serve(shared, addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "10.0.0.1"
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    addresses.current = "10.0.0.2"
    let bea = try await local.connect(name: "Bea")
    defer { Task { await bea.disconnect() } }

    // Ada's upload, going, partway through.
    addresses.current = "10.0.0.1"
    let offered = try #require(try await ada.client.uploadFile(name: "Report.pdf", path: ["Uploads"], size: 1_000))
    let socket = try await ServerTransfersTests.transfer(offered.referenceNumber, on: local, size: 1_000)
    try await socket.write(HotlineFileHeader(forkCount: 2).data())
    #expect(await eventually { await local.server.running.count == 1 ? true : nil } == true)

    // Bea's of the same name, in another case, isn't let in while it's going, and isn't told
    // anyone's uploading it.
    await ServerFilesTests.expect("Something with that name is already there.") {
      _ = try await bea.client.uploadFile(name: "report.PDF", path: ["Uploads"], size: 1_000)
    }
    // Nor is Ada's own second go at it, alongside the first.
    await ServerFilesTests.expect("That file is already being uploaded.") {
      _ = try await ada.client.uploadFile(name: "REPORT.PDF", path: ["Uploads"], size: 1_000)
    }
    await socket.close()
    #expect(await eventually { await local.server.offers.isEmpty ? true : nil } == true)
    // Nor once it's stopped, as what's there of it is Ada's to pick up again.
    await ServerFilesTests.expect("Something with that name is already there.") {
      _ = try await bea.client.uploadFile(name: "REPORT.pdf", path: ["Uploads"], size: 1_000)
    }
    #expect(try await ada.client.uploadFile(name: "Report.pdf", path: ["Uploads"], size: 0, resuming: true)?.resume != nil)
  }

  @Test func uploadsInADropBoxThatHaventFinishedAreOnlyTheirUploaders() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Drop Box"), withIntermediateDirectories: true)
    let addresses = TestAddresses()
    let local = try await Self.serve(shared, addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "10.0.0.1"
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    addresses.current = "10.0.0.2"
    let bea = try await local.connect(name: "Bea")
    defer { Task { await bea.disconnect() } }

    // Ada's, stopped partway.
    addresses.current = "10.0.0.1"
    let offered = try #require(try await ada.client.uploadFile(name: "Mine.txt", path: ["Drop Box"], size: 1_000))
    let socket = try await ServerTransfersTests.transfer(offered.referenceNumber, on: local, size: 1_000)
    try await socket.write(HotlineFileHeader(forkCount: 2).data())
    await socket.close()
    #expect(await eventually { await local.server.offers.isEmpty ? true : nil } == true)

    #expect(try await ada.client.getFileList(path: ["Drop Box"]).map(\.name) == ["Mine.txt"])
    #expect(try await bea.client.getFileList(path: ["Drop Box"]).isEmpty)
    // Told only that the name's taken, as a new one of it would be.
    await ServerFilesTests.expect("Something with that name is already there.") {
      _ = try await bea.client.uploadFile(name: "Mine.txt", path: ["Drop Box"], size: 0, resuming: true)
    }
    await ServerFilesTests.expect("Something with that name is already there.") {
      _ = try await bea.client.uploadFile(name: "Mine.txt", path: ["Drop Box"], size: 1_000)
    }
    #expect(try await ada.client.uploadFile(name: "Mine.txt", path: ["Drop Box"], size: 0, resuming: true)?.resume != nil)
  }

  @Test func aFolderUploadCantReachIntoADropBoxInsideWhatItAddsTo() async throws {
    let shared = try SharedFolder()
    try shared.file("Uploads/Class/Drop Box/Grades.txt", "A+")
    // From an upload of the guest's that stopped, as guests from this Mac are.
    ServerTransfersTests.mark(shared.folder.appending(path: "Uploads/Class"), as: "address 127.0.0.1")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    for names in [["Drop Box", "Grades.txt"], ["Drop Box", "New.txt"], ["Drop Box", "Inner", "New.txt"]] {
      let reference = try #require(try await guest.client.uploadFolder(name: "Class", path: ["Uploads"], fileCount: 1, totalSize: 100, resuming: true))
      let socket = try await ServerTransfersTests.transfer(reference, on: local)
      #expect(try await socket.read(2) == HotlineServer.folderAction(.nextFile))
      try await socket.write(Self.folderItem(names, isFolder: false))
      // Ended, without a word about what's there.
      #expect(await ServerTransfersTests.readAll(socket).isEmpty)
    }
    let inside = try FileManager.default.contentsOfDirectory(atPath: shared.folder.appending(path: "Uploads/Class/Drop Box").path(percentEncoded: false))
    #expect(inside == ["Grades.txt"])
  }

  @Test func onlyWhoeverStartedOneCanPickItUpInAFolderUpload() async throws {
    let shared = try SharedFolder()
    let partial = try shared.file("Uploads/Album/.Two.bin.hotline-upload", data: ServerTransfersTests.bytes(1_000))
    _ = setxattr(partial.path(percentEncoded: false), HotlineServerShare.uploaderName, "address 10.0.0.9", 16, 0, 0)
    // In a folder from an upload of the guest's that stopped, as guests from this Mac are.
    ServerTransfersTests.mark(shared.folder.appending(path: "Uploads/Album"), as: "address 127.0.0.1")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let reference = try #require(try await guest.client.uploadFolder(name: "Album", path: ["Uploads"], fileCount: 1, totalSize: 100, resuming: true))
    let socket = try await ServerTransfersTests.transfer(reference, on: local)
    #expect(try await socket.read(2) == HotlineServer.folderAction(.nextFile))
    try await socket.write(Self.folderItem(["Two.bin"], isFolder: false))
    // Someone else's is passed by, as if it were there.
    #expect(try await socket.read(2) == HotlineServer.folderAction(.nextFile))
    await socket.close()
  }

  // MARK: - Drop Boxes

  @Test func pathsThroughADropBoxStopAtItWhateverIsThere() async throws {
    let shared = try SharedFolder()
    try shared.file("Drop Box/Inner/Secret.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    // The same answer, whether there's something by that name or not.
    for path in [["Drop Box", "Inner"], ["Drop Box", "Missing"], ["Drop Box", "Inner", "Deeper"]] {
      await ServerFilesTests.expect("You can't see inside drop boxes.") { _ = try await guest.client.getFileList(path: path) }
    }
  }

  @Test func dropBoxesCantBeTakenAwayByThoseWhoCantSeeIn() async throws {
    let shared = try SharedFolder()
    try shared.file("Drop Box/Secret.txt")
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Other"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    let access = HotlineUserAccessOptions.guest.union([.canDeleteFolders, .canMoveFolders])
    try await admin.client.createUser(name: "Tidier", login: "tidier", password: "pw", access: access.rawValue)
    let tidier = try await local.connect(name: "Tidier", login: "tidier", password: "pw")
    defer { Task { await tidier.disconnect() } }

    await ServerFilesTests.expect("You can't see inside drop boxes.") { try await tidier.client.deleteFile(name: "Drop Box", path: []) }
    await ServerFilesTests.expect("You can't see inside drop boxes.") { try await tidier.client.moveFile(name: "Drop Box", path: [], to: ["Other"]) }
    #expect(FileManager.default.fileExists(atPath: shared.folder.appending(path: "Drop Box/Secret.txt").path(percentEncoded: false)))
  }

  // MARK: - The Shared Folder

  @Test func whatFinderHidesStaysHidden() async throws {
    let shared = try SharedFolder()
    let flagged = try shared.file("Flagged.txt")
    #expect(chflags(flagged.path(percentEncoded: false), UInt32(UF_HIDDEN)) == 0)
    let folder = shared.folder.appending(component: "Private")
    try shared.file("Private/Inside.txt")
    var info = [UInt8](repeating: 0, count: 32)
    info[8] = 0x40
    #expect(setxattr(folder.path(percentEncoded: false), "com.apple.FinderInfo", &info, 32, 0, 0) == 0)
    try shared.file("Shown.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    #expect(try await guest.client.getFileList().map(\.name) == ["Shown.txt"])
    // Not even by naming it.
    await ServerFilesTests.expect("That file or folder can't be found.") { _ = try await guest.client.getFileList(path: ["Private"]) }
    await ServerFilesTests.expect("That file or folder can't be found.") { _ = try await guest.client.downloadFile(name: "Flagged.txt", path: []) }
  }

  @Test func namesThatReadAsPathsOrTurnTextAroundArentTaken() {
    #expect(HotlineServerShare.diskName(for: "a/b") == "a:b")
    for name in ["a/../b", "a//b", "a/./b", "a/", "/a", "Report\u{202E}fdp.exe", "x\u{2066}y"] {
      #expect(HotlineServerShare.diskName(for: name) == nil, "\(name)")
    }
  }

  @Test func foldersReadByManyAtOnceAreReadWhole() async throws {
    let shared = try SharedFolder()
    for index in 0..<300 {
      try shared.file("File \(index).txt")
    }
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    var clients: [TestClient] = []
    for index in 0..<3 {
      clients.append(try await local.connect(name: "Reader \(index)"))
    }
    defer { Task { for client in clients { await client.disconnect() } } }
    let counts = try await withThrowingTaskGroup(of: Int.self) { group in
      for client in clients {
        for _ in 0..<8 {
          group.addTask {
            try await client.client.getFileList().count
          }
        }
      }
      return try await group.reduce(into: []) { $0.append($1) }
    }
    #expect(counts.count == 24)
    #expect(counts.allSatisfy { $0 == 300 })
  }

  @Test func foldersDownloadOnlyForThoseWhoCanDownloadFiles() async throws {
    let shared = try SharedFolder()
    try shared.file("Stuff/Inside.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    try await admin.client.createUser(name: "Folders", login: "folders", password: "pw", access: HotlineUserAccessOptions.guest.subtracting(.canDownloadFiles).rawValue)
    let folders = try await local.connect(name: "Folders", login: "folders", password: "pw")
    defer { Task { await folders.disconnect() } }
    await ServerFilesTests.expect("You can't download folders on this server.") { _ = try await folders.client.downloadFolder(name: "Stuff", path: []) }
  }

  // MARK: - Transfers

  @Test func aCancelledTransferDoesntWaitOutItsTurnToGo() async throws {
    let shared = try SharedFolder()
    try shared.file("Slow.bin", data: ServerTransfersTests.bytes(100_000))
    // So slow each piece waits ten seconds.
    let local = try await Self.serve(shared) { $0.files.downloads.bytesPerSecondPerPerson = 100 }
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    let offered = try #require(try await guest.client.downloadFile(name: "Slow.bin", path: []))
    let socket = try await ServerTransfersTests.transfer(offered.referenceNumber, on: local)
    let going = try #require(await eventually { await local.server.transfers().first })
    let started = ContinuousClock.now
    await local.server.cancelTransfer(going.id)
    #expect(await eventually { await local.server.running.isEmpty ? true : nil } == true)
    #expect(ContinuousClock.now - started < .seconds(5))
    await socket.close()
  }

  // MARK: - The Gate

  @Test func aTransferConnectionThatNeverArrivesIsForgotten() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 100, newPerSecond: 100, openPerAddress: 8, openInAll: 100, arrivingFor: .seconds(15)))
    let start = ContinuousClock.now
    // As when their TLS never finishes: let in, and never handed over.
    #expect(gate.transferRefusal(for: "10.0.0.1", now: start) == nil)
    #expect(gate.transferRefusal(for: "10.0.0.1", now: start) == nil)
    #expect(gate.transferRefusal(for: "10.0.0.1", now: start) == .tooMany)
    #expect(gate.transferRefusal(for: "10.0.0.1", now: start + .seconds(16)) == nil)
  }

  @Test func floodingTheTransferPortDoesntKeepPeopleOut() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 20, newPerSecond: 40, openPerAddress: 8, openInAll: 100))
    let now = ContinuousClock.now
    // One address, connecting and hanging up, as fast as it can.
    var taken = 0
    for _ in 0..<100 where gate.transferRefusal(for: "10.0.0.1", now: now) == nil {
      gate.handedOver("10.0.0.1")
      gate.closedTransfer("10.0.0.1")
      taken += 1
    }
    #expect(taken == 20)
    // And from everywhere: people still get in.
    for index in 0..<100 {
      _ = gate.transferRefusal(for: "10.1.\(index / 200).\(index % 200)", now: now)
    }
    #expect(gate.refusal(for: "10.2.0.1", now: now) == nil)
  }

  @Test func guessingReferencesIsTurnedAway() {
    let gate = HotlineServerGate(limits: .init(newPerMinutePerAddress: 100, newPerSecond: 100, openPerAddress: 8, openInAll: 100))
    let now = ContinuousClock.now
    for _ in 0..<HotlineServerGate.maxFailedClaims {
      gate.claimFailed("10.0.0.1", now: now)
    }
    #expect(gate.transferRefusal(for: "10.0.0.1", now: now) == .tooOften)
    #expect(gate.transferRefusal(for: "10.0.0.2", now: now) == nil)
    gate.prune(now: now + .seconds(61))
    #expect(gate.transferRefusal(for: "10.0.0.1", now: now + .seconds(61)) == nil)
  }

  @Test func neighborsCountTogetherAndOnlyThisMacIsThisMac() throws {
    #expect(HotlineServerGate.counted("fe80::1:2").contains { $0.key.hasPrefix("nearby fe80:0:0:0") && $0.share == HotlineServerGate.neighborhoodShare })
    #expect(HotlineServerGate.counted("fe80::1:2").first?.key == "fe80::1:2")
    let compatible = NWEndpoint.hostPort(host: .ipv6(try #require(IPv6Address("::7f00:1"))), port: 5500)
    #expect(HotlineServerConnection.address(of: compatible) != "127.0.0.1")
    let mapped = NWEndpoint.hostPort(host: .ipv6(try #require(IPv6Address("::ffff:127.0.0.1"))), port: 5500)
    #expect(HotlineServerConnection.address(of: mapped) == "127.0.0.1")
  }

  @Test func activityCantBeNumberedPastTheEnd() {
    let log = HotlineServerActivityLog(after: 0)
    log.advance(past: Int64.max)
  }

  // MARK: -

  static func serve(_ shared: SharedFolder, addresses: TestAddresses? = nil, _ configure: (inout HotlineServerConfiguration) -> Void = { _ in }) async throws -> LocalServer {
    let local = try await LocalServer.start(addresses: addresses) {
      $0.files.isOn = true
      configure(&$0)
    }
    await local.server.share(try shared.share())
    return local
  }

  /// A folder upload's header for something in it, as a client sends it.
  static func folderItem(_ names: [String], isFolder: Bool) -> Data {
    var body = Data()
    body.append(UInt16(isFolder ? 1 : 0), endian: .big)
    body.append(UInt16(names.count), endian: .big)
    for name in names {
      body.append(contentsOf: [0, 0, UInt8(name.utf8.count)])
      body.append(Data(name.utf8))
    }
    var header = Data()
    header.append(UInt16(body.count), endian: .big)
    return header + body
  }
}
