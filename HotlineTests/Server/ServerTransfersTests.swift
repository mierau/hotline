import Darwin
import Foundation
import NetSocket
import Testing
@testable import Hotline

/// Downloads and uploads from a server's shared folder, with Hotline's own transfer clients, and
/// by hand, as classic clients and misbehaving ones do: whole files with their forks, picked up
/// partway, previews, the line downloads wait in, limits, and what ends a transfer.
@MainActor
struct ServerTransfersTests {
  // MARK: - Downloads

  @Test func downloadsArriveWholeWithTheirForksAndWhatsKnownAboutThem() async throws {
    let shared = try SharedFolder()
    let body = Self.bytes(300_000)
    try shared.file("Archive.sit", data: body, resource: Data("resources".utf8), type: "SIT!", creator: "SITx", comment: "Old things")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let offered = try #require(try await guest.client.downloadFile(name: "Archive.sit", path: []))
    #expect(offered.waitingCount == 0)
    #expect(offered.fileSize == body.count + 9)
    let here = try SharedFolder()
    let downloaded = try await Self.download(offered, from: local, to: here.folder.appending(component: "Archive.sit"))
    #expect(try Data(contentsOf: downloaded) == body)
    #expect(Self.attribute("com.apple.ResourceFork", of: downloaded) == Data("resources".utf8))
    #expect(Self.codes(of: downloaded) == "SIT! SITx")
    #expect(Self.comment(of: downloaded) == "Old things")

    // Counted, and noted as theirs.
    await Self.settled(local)
    await local.server.writeActivity()
    #expect(try await local.database.statistics(since: .distantPast).downloads == 1)
    let activity = try await local.database.activity(of: nil, limit: 100)
    #expect(activity.contains { $0.kind == .downloaded && $0.transfer == HotlineServerActivity.Transfer(path: "Archive.sit", done: Int64(body.count + 9), size: Int64(body.count + 9), status: .finished) })
    #expect(await local.server.offers.isEmpty)
  }

  @Test func aDownloadPickedUpPartwaySendsOnlyWhatsLeftOfEachFork() async throws {
    let shared = try SharedFolder()
    let body = Self.bytes(100_000)
    try shared.file("Movie.mov", data: body, resource: Data("rsrc!".utf8))
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let offered = try #require(try await guest.client.downloadFile(name: "Movie.mov", path: [], dataOffset: 60_000))
    let socket = try await Self.transfer(offered.referenceNumber, on: local)
    let sent = await Self.readAll(socket)
    #expect(sent.count == Int(offered.transferSize))
    var rest = sent
    func take(_ count: Int) -> Data {
      defer { rest = Data(rest.dropFirst(count)) }
      return Data(rest.prefix(count))
    }
    let header = try #require(HotlineFileHeader(from: take(24)))
    #expect(header.forkCount == 3)
    let info = try #require(HotlineFileForkHeader(from: take(16)))
    #expect(info.isInfoFork)
    #expect(HotlineFileInfoFork(from: take(Int(info.dataSize)))?.name == "Movie.mov")
    let data = try #require(HotlineFileForkHeader(from: take(16)))
    #expect(data.isDataFork && data.dataSize == 40_000)
    #expect(take(40_000) == Data(body.suffix(40_000)))
    let resource = try #require(HotlineFileForkHeader(from: take(16)))
    #expect(resource.isResourceFork && resource.dataSize == 5)
    #expect(rest == Data("rsrc!".utf8))
  }

  @Test func previewsAreJustTheDataAsItIs() async throws {
    let shared = try SharedFolder()
    let body = Self.bytes(5_000)
    try shared.file("Photo.jpg", data: body, resource: Data("icon".utf8))
    try shared.file("Empty.jpg", data: Data())
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let offered = try #require(try await guest.client.downloadFile(name: "Photo.jpg", path: [], preview: true))
    #expect(offered.transferSize == 5_000)
    #expect(await Self.readAll(try await Self.transfer(offered.referenceNumber, on: local)) == body)
    // An empty one has nothing to fetch.
    #expect(try await guest.client.downloadFile(name: "Empty.jpg", path: [], preview: true) == nil)
  }

  @Test func downloadingNeedsAnAccountThatCanAndSomethingThatsThere() async throws {
    let shared = try SharedFolder()
    try shared.file("Read Me.txt")
    try shared.file("Folder/Inside.txt")
    try shared.file("Drop Box/Secret.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    try await admin.client.createUser(name: "Looker", login: "looker", password: "pw", access: HotlineUserAccessOptions.guest.subtracting(.canDownloadFiles).rawValue)
    let looker = try await local.connect(name: "Looker", login: "looker", password: "pw")
    defer { Task { await looker.disconnect() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    await ServerFilesTests.expect("You can't download files on this server.") { _ = try await looker.client.downloadFile(name: "Read Me.txt", path: []) }
    await ServerFilesTests.expect("That file or folder can't be found.") { _ = try await guest.client.downloadFile(name: "Missing.txt", path: []) }
    await ServerFilesTests.expect("That file or folder can't be found.") { _ = try await guest.client.downloadFile(name: "Folder", path: []) }
    await ServerFilesTests.expect("You can't see inside drop boxes.") { _ = try await guest.client.downloadFile(name: "Secret.txt", path: ["Drop Box"]) }
    #expect(await local.server.offers.isEmpty)
  }

  @Test func transfersAreOnlyForWhereTheyWereOffered() async throws {
    let shared = try SharedFolder()
    try shared.file("Read Me.txt", "Hello there")
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) { $0.files.isOn = true }
    defer { Task { await local.stop() } }
    await local.server.share(try shared.share())
    addresses.current = "10.0.0.1"
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    let offered = try #require(try await guest.client.downloadFile(name: "Read Me.txt", path: []))

    addresses.current = "10.0.0.2"
    #expect(await Self.readAll(try await Self.transfer(offered.referenceNumber, on: local)).isEmpty)
    addresses.current = "10.0.0.1"
    #expect(await Self.readAll(try await Self.transfer(offered.referenceNumber, on: local)).count == Int(offered.transferSize))
    // And once it's been fetched, it's gone.
    #expect(await Self.readAll(try await Self.transfer(offered.referenceNumber, on: local)).isEmpty)
  }

  @Test func anIPv6AddressIsTheSameMachineThroughoutItsNetwork() {
    #expect(HotlineServerGate.isSameMachine("2001:db8:1:2::10", "2001:db8:1:2:aaaa::1"))
    #expect(!HotlineServerGate.isSameMachine("2001:db8:1:2::10", "2001:db8:1:3::10"))
    #expect(!HotlineServerGate.isSameMachine("fe80::1", "fe80::2"))
    #expect(!HotlineServerGate.isSameMachine("10.0.0.1", "10.0.0.2"))
    #expect(HotlineServerGate.isSameMachine("10.0.0.1", "10.0.0.1"))
  }

  // MARK: - Uploads

  @Test func uploadsArriveWholeWithWhatsKnownAboutThem() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    let here = try SharedFolder()
    let body = Self.bytes(250_000)
    let url = try here.file("Notes.txt", data: body, resource: Data("styles".utf8), type: "TEXT", creator: "ttxt", comment: "Mine")

    try await Self.upload(url, as: "Notes.txt", to: ["Uploads"], by: guest, on: local)
    let arrived = shared.folder.appending(path: "Uploads/Notes.txt")
    #expect(try Data(contentsOf: arrived) == body)
    #expect(Self.attribute("com.apple.ResourceFork", of: arrived) == Data("styles".utf8))
    #expect(Self.codes(of: arrived) == "TEXT ttxt")
    #expect(Self.comment(of: arrived) == "Mine")
    // Readable by everyone, and checked before it's opened, as what comes from elsewhere is.
    var info = stat()
    #expect(stat(arrived.path(percentEncoded: false), &info) == 0 && info.st_mode & 0o777 == 0o644)
    #expect(Self.attribute("com.apple.quarantine", of: arrived) != nil)
    // Nothing's left of it coming in.
    #expect(try FileManager.default.contentsOfDirectory(atPath: shared.folder.appending(component: "Uploads").path(percentEncoded: false)) == ["Notes.txt"])

    await Self.settled(local)
    await local.server.writeActivity()
    #expect(try await local.database.statistics(since: .distantPast).uploads == 1)
    let activity = try await local.database.activity(of: nil, limit: 100)
    #expect(activity.contains { $0.kind == .uploaded && $0.transfer?.path == "Uploads/Notes.txt" && $0.transfer?.done == Int64(body.count + 6) && $0.transfer?.status == .finished })
  }

  @Test func uploadsGoOnlyWhereTheyreAllowedAndNeverOverAnything() async throws {
    let shared = try SharedFolder()
    try shared.file("Uploads/Taken.txt")
    try shared.file("Uploads/Made in Finder/Thing.txt")
    try shared.file("Drop Box/Inner/Deep.txt")
    try shared.file("Other/Thing.txt")
    let local = try await Self.serve(shared) { $0.files.uploads = .init(atOnce: 0, atOncePerPerson: 0) }
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    // A guest uploads only to folders for uploads.
    await ServerFilesTests.expect("You can only upload to upload folders and drop boxes.") { _ = try await guest.client.uploadFile(name: "New.txt", path: [], size: 100) }
    await ServerFilesTests.expect("You can only upload to upload folders and drop boxes.") { _ = try await guest.client.uploadFile(name: "New.txt", path: ["Other"], size: 100) }
    #expect(try await guest.client.uploadFile(name: "New.txt", path: ["Uploads"], size: 100) != nil)
    #expect(try await guest.client.uploadFile(name: "New.txt", path: ["Drop Box"], size: 100) != nil)
    // Into a drop box, but not anywhere inside one.
    await ServerFilesTests.expect("You can't see inside drop boxes.") { _ = try await guest.client.uploadFile(name: "New.txt", path: ["Drop Box", "Inner"], size: 100) }
    // A folder that's there isn't added to, when it isn't from an upload of theirs that stopped,
    // as one made in Finder isn't, asked or not.
    for (name, path) in [("Made in Finder", ["Uploads"]), ("Inner", ["Drop Box"])] {
      for resuming in [true, false] {
        await ServerFilesTests.expect("Something with that name is already there.") {
          _ = try await guest.client.uploadFolder(name: name, path: path, fileCount: 1, totalSize: 100, resuming: resuming)
        }
      }
    }
    // Nothing's replaced, and two never go to one place.
    await ServerFilesTests.expect("Something with that name is already there.") { _ = try await guest.client.uploadFile(name: "Taken.txt", path: ["Uploads"], size: 100) }
    await ServerFilesTests.expect("That file is already being uploaded.") { _ = try await guest.client.uploadFile(name: "New.txt", path: ["Uploads"], size: 100) }
    await ServerFilesTests.expect("That name can't be used.") { _ = try await guest.client.uploadFile(name: "..", path: ["Uploads"], size: 100) }
    await ServerFilesTests.expect("That name can't be used.") { _ = try await guest.client.uploadFile(name: ".hidden", path: ["Uploads"], size: 100) }
  }

  @Test func uploadsNeedRoomLeft() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)

    // With only a little more free than is always kept.
    let local = try await LocalServer.start {
      $0.files.isOn = true
    }
    defer { Task { await local.stop() } }
    await local.server.share(try shared.share(freeSpace: HotlineServerShare.minimumFree + 1_000))
    let tight = try await local.connect()
    defer { Task { await tight.disconnect() } }
    await ServerFilesTests.expect("There isn't room for that on this server.") { _ = try await tight.client.uploadFile(name: "Big.bin", path: ["Uploads"], size: 2_000) }
    #expect(try await tight.client.uploadFile(name: "Small.bin", path: ["Uploads"], size: 500) != nil)
  }

  @Test func anUploadThatStopsPartwayIsListedAndPickedUpWhereItStopped() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    let here = try SharedFolder()
    let body = Self.bytes(200_000)
    let url = try here.file("Big.bin", data: body)
    let flattened = try HotlineFlattenedFile(file: url)

    // Half of it, then the connection's lost.
    let offered = try #require(try await guest.client.uploadFile(name: "Big.bin", path: ["Uploads"], size: UInt32(flattened.size)))
    let socket = try await Self.transfer(offered.referenceNumber, on: local, size: UInt32(flattened.size))
    var start = HotlineFileHeader(forkCount: flattened.forkCount).data()
    start.append(HotlineFileForkHeader(type: HotlineFileForkType.info.rawValue, dataSize: UInt32(flattened.info.count)).data())
    start.append(flattened.info)
    start.append(HotlineFileForkHeader(type: HotlineFileForkType.data.rawValue, dataSize: UInt32(body.count)).data())
    try await socket.write(start + body.prefix(100_000))
    await socket.close()
    #expect(await eventually { await local.server.offers.isEmpty ? true : nil } == true)

    // It's listed as one that hasn't finished, under the name it'll have.
    let listed = try #require(try await guest.client.getFileList(path: ["Uploads"]).first)
    #expect(listed.name == "Big.bin" && listed.type == "HTft" && listed.creator == "HTLC" && listed.fileSize == 100_000)

    let picked = try #require(try await guest.client.uploadFile(name: "Big.bin", path: ["Uploads"], size: 0, resuming: true))
    #expect(picked.resume == HotlineFileResumeData(dataOffset: 100_000))
    let upload = try #require(HotlineFileUploadClient(fileURL: url, address: "127.0.0.1", port: Int(local.port), reference: picked.referenceNumber, resume: picked.resume))
    try await upload.upload()
    #expect(try Data(contentsOf: shared.folder.appending(path: "Uploads/Big.bin")) == body)
    #expect(try FileManager.default.contentsOfDirectory(atPath: shared.folder.appending(component: "Uploads").path(percentEncoded: false)) == ["Big.bin"])
  }

  @Test func whatIsntAFileAsClientsSendThemIsntTaken() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared) { $0.files.uploads = .init(atOnce: 0, atOncePerPerson: 0) }
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    let file = HotlineFileHeader(forkCount: 2).data()

    // Squeezed, which no client does.
    let squeezed = Data(endian: .big) {
      HotlineFileForkType.data.rawValue
      UInt32(1)
      UInt32.zero
      UInt32(4)
    }
    // A fork bigger than all it said it was sending.
    let tooBig = HotlineFileForkHeader(type: HotlineFileForkType.data.rawValue, dataSize: 1_000).data()
    // An info fork far bigger than any is.
    let hugeInfo = HotlineFileForkHeader(type: HotlineFileForkType.info.rawValue, dataSize: 1_000_000).data()
    for (name, fork, size) in [("Squeezed.bin", squeezed, 200), ("Too Big.bin", tooBig, 200), ("Huge Info.bin", hugeInfo, 2_000_000)] as [(String, Data, UInt32)] {
      let offered = try #require(try await guest.client.uploadFile(name: name, path: ["Uploads"], size: size))
      let socket = try await Self.transfer(offered.referenceNumber, on: local, size: size)
      try await socket.write(file + fork + Data(repeating: 7, count: 100))
      #expect(await Self.readAll(socket).isEmpty)
    }
    #expect(await eventually { await local.server.offers.isEmpty ? true : nil } == true)
    let names = try FileManager.default.contentsOfDirectory(atPath: shared.folder.appending(component: "Uploads").path(percentEncoded: false))
    #expect(!names.contains { !$0.hasPrefix(".") })
  }

  // MARK: - The Line

  @Test func downloadsPastWhatOnePersonCanHaveWaitInLineAndGoInTurn() async throws {
    let shared = try SharedFolder()
    try shared.file("One.txt", "one")
    try shared.file("Two.txt", "two")
    let local = try await Self.serve(shared) { $0.files.downloads = .init(atOnce: 10, atOncePerPerson: 1) }
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let first = try #require(try await guest.client.downloadFile(name: "One.txt", path: []))
    let second = try #require(try await guest.client.downloadFile(name: "Two.txt", path: []))
    #expect(first.waitingCount == 0)
    #expect(second.waitingCount == 1)

    // Hotline connects for one in line at once, and it waits there for its turn.
    let here = try SharedFolder()
    let waiting = Task { try await Self.download(second, from: local, to: here.folder.appending(component: "Two.txt")) }
    #expect(await eventually { await local.server.parked.count == 1 ? true : nil } == true)
    let one = try await Self.download(first, from: local, to: here.folder.appending(component: "One.txt"))
    #expect(try String(contentsOf: one, encoding: .utf8) == "one")
    #expect(try String(contentsOf: try await waiting.value, encoding: .utf8) == "two")
    // Classic clients are told when it's their turn, which they wait for before connecting.
    let told = await guest.events.first { event in
      if case .downloadQueued(let reference, let position) = event, reference == second.referenceNumber { position } else { nil }
    }
    #expect(told == 0)
  }

  @Test func oneDownloadsWaitDoesntHoldUpSomeoneElses() async throws {
    let shared = try SharedFolder()
    for name in ["A.txt", "B.txt", "C.txt"] {
      try shared.file(name)
    }
    // Guests from two places, which are two people, as guests from one are one.
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) {
      $0.files.isOn = true
      $0.files.downloads = .init(atOnce: 2, atOncePerPerson: 1)
    }
    defer { Task { await local.stop() } }
    await local.server.share(try shared.share())
    addresses.current = "10.0.0.1"
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    addresses.current = "10.0.0.2"
    let bea = try await local.connect(name: "Bea")
    defer { Task { await bea.disconnect() } }

    _ = try #require(try await ada.client.downloadFile(name: "A.txt", path: []))
    let adaSecond = try #require(try await ada.client.downloadFile(name: "B.txt", path: []))
    let beaFirst = try #require(try await bea.client.downloadFile(name: "C.txt", path: []))
    // Ada's second waits for hers, but Bea's goes past it.
    #expect(adaSecond.waitingCount == 1)
    #expect(beaFirst.waitingCount == 0)
  }

  @Test func aDownloadWaitingInLineCanBeTakenBackOrGivenUp() async throws {
    let shared = try SharedFolder()
    for name in ["A.txt", "B.txt", "C.txt"] {
      try shared.file(name)
    }
    let local = try await Self.serve(shared) { $0.files.downloads = .init(atOnce: 1, atOncePerPerson: 0) }
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    _ = try #require(try await guest.client.downloadFile(name: "A.txt", path: []))
    let second = try #require(try await guest.client.downloadFile(name: "B.txt", path: []))
    let third = try #require(try await guest.client.downloadFile(name: "C.txt", path: []))
    #expect(third.waitingCount == 2)

    await guest.client.killDownload(reference: second.referenceNumber)
    // The one behind moves up.
    let moved = await guest.events.first { event in
      if case .downloadQueued(let reference, let position) = event, reference == third.referenceNumber { position } else { nil }
    }
    #expect(moved == 1)
    #expect(await local.server.offers[second.referenceNumber] == nil)

    // Connecting for it and hanging up gives up its place too, as Hotline does for one it won't wait for.
    let socket = try await Self.transfer(third.referenceNumber, on: local)
    #expect(await eventually { await local.server.parked.count == 1 ? true : nil } == true)
    await socket.close()
    #expect(await eventually { await local.server.offers[third.referenceNumber] == nil ? true : nil } == true)
    #expect(await local.server.parked.isEmpty)
  }

  @Test func everyDownloadInLineCanConnectToWaitForItsTurn() async throws {
    let shared = try SharedFolder()
    let names = (1...12).map { "File \($0).txt" }
    for name in names {
      try shared.file(name)
    }
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) {
      $0.files.isOn = true
      $0.files.downloads = .init(atOnce: 1, atOncePerPerson: 1)
    }
    defer { Task { await local.stop() } }
    await local.server.share(try shared.share())
    // From elsewhere, where only so many connections at once are taken from one address.
    addresses.current = "10.0.0.1"
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    var offered: [UInt32] = []
    for name in names {
      offered.append(try #require(try await guest.client.downloadFile(name: name, path: [])).referenceNumber)
    }
    var sockets: [NetSocket] = []
    for reference in offered.dropFirst() {
      sockets.append(try await Self.transfer(reference, on: local))
    }
    #expect(await eventually { await local.server.parked.count == names.count - 1 ? true : nil } == true)
    for socket in sockets {
      await socket.close()
    }
  }

  @Test func uploadsPastWhatCanGoAreTurnedAwayToTryAgain() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses) {
      $0.files.isOn = true
      $0.files.uploads = .init(atOnce: 2, atOncePerPerson: 1)
    }
    defer { Task { await local.stop() } }
    await local.server.share(try shared.share())
    var people: [TestClient] = []
    for (name, address) in [("Ada", "10.0.0.1"), ("Bea", "10.0.0.2"), ("Cat", "10.0.0.3")] {
      addresses.current = address
      people.append(try await local.connect(name: name))
    }
    defer { Task { for person in people { await person.disconnect() } } }
    let (ada, bea, cat) = (people[0], people[1], people[2])

    #expect(try await ada.client.uploadFile(name: "A.txt", path: ["Uploads"], size: 100) != nil)
    await ServerFilesTests.expect("You're uploading as many files at once as this server allows. Try again once one's done.") {
      _ = try await ada.client.uploadFile(name: "B.txt", path: ["Uploads"], size: 100)
    }
    #expect(try await bea.client.uploadFile(name: "C.txt", path: ["Uploads"], size: 100) != nil)
    await ServerFilesTests.expect("This server is taking as many uploads as it can right now. Try again shortly.") {
      _ = try await cat.client.uploadFile(name: "D.txt", path: ["Uploads"], size: 100)
    }
  }

  @Test func aSpeedLimitHoldsADownloadBack() async throws {
    let shared = try SharedFolder()
    let body = Self.bytes(400_000)
    try shared.file("Big.bin", data: body)
    let local = try await Self.serve(shared) { $0.files.downloads.bytesPerSecondPerPerson = 200_000 }
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let offered = try #require(try await guest.client.downloadFile(name: "Big.bin", path: []))
    let started = ContinuousClock.now
    let here = try SharedFolder()
    let downloaded = try await Self.download(offered, from: local, to: here.folder.appending(component: "Big.bin"))
    let took = ContinuousClock.now - started
    #expect(try Data(contentsOf: downloaded) == body)
    #expect(took > .milliseconds(1_500))
    #expect(took < .seconds(10))
  }

  // MARK: - Ending

  @Test func anUploadThatStopsComingIsLetGo() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared) { $0.limits.transferTimeout = .seconds(1) }
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let offered = try #require(try await guest.client.uploadFile(name: "Slow.bin", path: ["Uploads"], size: 1_000))
    let socket = try await Self.transfer(offered.referenceNumber, on: local, size: 1_000)
    try await socket.write(HotlineFileHeader(forkCount: 2).data())
    #expect(await eventually { await local.server.running.count == 1 ? true : nil } == true)
    #expect(await eventually(within: .seconds(8)) { await local.server.running.isEmpty ? true : nil } == true)
    #expect(await Self.readAll(socket).isEmpty)
    await socket.close()
  }

  @Test func leavingEndsWhatsGoingAndWaiting() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    try shared.file("A.txt")
    try shared.file("B.txt")
    let local = try await Self.serve(shared) { $0.files.downloads = .init(atOnce: 0, atOncePerPerson: 1) }
    defer { Task { await local.stop() } }
    let guest = try await local.connect()

    let upload = try #require(try await guest.client.uploadFile(name: "Slow.bin", path: ["Uploads"], size: 1_000))
    let uploading = try await Self.transfer(upload.referenceNumber, on: local, size: 1_000)
    try await uploading.write(HotlineFileHeader(forkCount: 2).data())
    _ = try #require(try await guest.client.downloadFile(name: "A.txt", path: []))
    let waiting = try #require(try await guest.client.downloadFile(name: "B.txt", path: []))
    let parked = try await Self.transfer(waiting.referenceNumber, on: local)
    #expect(await eventually {
      let (running, parked) = (await local.server.running.count, await local.server.parked.count)
      return running == 1 && parked == 1 ? true : nil
    } == true)

    await guest.disconnect()
    #expect(await eventually {
      let (offers, running, parked) = (await local.server.offers.count, await local.server.running.count, await local.server.parked.count)
      return offers + running + parked == 0 ? true : nil
    } == true)
    #expect(await Self.readAll(uploading).isEmpty)
    #expect(await Self.readAll(parked).isEmpty)
  }

  @Test func stoppingEndsEveryTransfer() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared)
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    let upload = try #require(try await guest.client.uploadFile(name: "Slow.bin", path: ["Uploads"], size: 1_000))
    let uploading = try await Self.transfer(upload.referenceNumber, on: local, size: 1_000)
    try await uploading.write(HotlineFileHeader(forkCount: 2).data())
    #expect(await eventually { await local.server.running.count == 1 ? true : nil } == true)

    await local.stop()
    #expect(await local.server.offers.isEmpty)
    #expect(await local.server.running.isEmpty)
    #expect(await Self.readAll(uploading).isEmpty)
  }

  @Test func turningSharingOffEndsTransfersOfIt() async throws {
    let shared = try SharedFolder()
    try shared.file("A.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    _ = try #require(try await guest.client.downloadFile(name: "A.txt", path: []))

    var configuration = local.configuration
    configuration.files.isOn = false
    try await local.server.update(configuration)
    #expect(await local.server.offers.isEmpty)
  }

  // MARK: - Folders

  @Test func foldersDownloadWithWhatsInThemAndNothingTheyShouldnt() async throws {
    let shared = try SharedFolder()
    let deepest = Self.bytes(100_000)
    try shared.file("Stuff/Read Me.txt", "top")
    try shared.file("Stuff/Inner/Deep.txt", "deep")
    try shared.file("Stuff/Inner/Deeper/Deepest.bin", data: deepest, resource: Data("r".utf8))
    try shared.file("Stuff/.hidden", "hidden")
    try shared.file("Stuff/Drop Box/Secret.txt", "secret")
    try shared.link("Stuff/Loop", to: shared.folder.appending(component: "Stuff").path(percentEncoded: false))
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let offered = try #require(try await guest.client.downloadFolder(name: "Stuff", path: []))
    // Inner, Deep.txt, Deeper, Deepest.bin and Read Me.txt, and not what's hidden, a drop box
    // they can't see into, or a link to a folder, which would go round and round.
    #expect(offered.itemCount == 5)
    let here = try SharedFolder()
    let client = HotlineFolderDownloadClient(address: "127.0.0.1", port: Int(local.port), reference: offered.referenceNumber, size: offered.transferSize, itemCount: offered.itemCount)
    let folder = try await client.download(to: .url(here.folder.appending(component: "Stuff")))
    #expect(try String(contentsOf: folder.appending(path: "Read Me.txt"), encoding: .utf8) == "top")
    #expect(try String(contentsOf: folder.appending(path: "Inner/Deep.txt"), encoding: .utf8) == "deep")
    #expect(try Data(contentsOf: folder.appending(path: "Inner/Deeper/Deepest.bin")) == deepest)
    #expect(Self.attribute("com.apple.ResourceFork", of: folder.appending(path: "Inner/Deeper/Deepest.bin")) == Data("r".utf8))
    let there = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted()
    #expect(there == ["Inner", "Read Me.txt"])

    await Self.settled(local)
    await local.server.writeActivity()
    #expect(try await local.database.statistics(since: .distantPast).downloads == 3)
    let activity = try await local.database.activity(of: nil, limit: 100)
    #expect(activity.count { $0.kind == .downloaded } == 1)
    #expect(activity.contains { $0.kind == .downloaded && $0.transfer?.path == "Stuff" && $0.transfer?.isFolder == true })
  }

  @Test func aDropBoxCantBeDownloadedAsAFolderByThoseWhoCantSeeIn() async throws {
    let shared = try SharedFolder()
    try shared.file("Drop Box/Secret.txt", "secret")
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Empty"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    await ServerFilesTests.expect("You can't see inside drop boxes.") { _ = try await guest.client.downloadFolder(name: "Drop Box", path: []) }
    // Nor how much is in it.
    let listed = try #require(try await guest.client.getFileList().first { $0.name == "Drop Box" })
    #expect(listed.fileSize == 0)
    // A folder with nothing in it has nothing to fetch.
    #expect(try await guest.client.downloadFolder(name: "Empty", path: []) == nil)
    #expect(await local.server.offers.isEmpty)
  }

  @Test func foldersUploadWithWhatsInThem() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    let here = try SharedFolder()
    let four = Self.bytes(150_000)
    try here.file("Album/One.txt", "one")
    try here.file("Album/Two/Three.txt", "three")
    let album = here.folder.appending(component: "Album")
    try here.file("Album/Two/Four.bin", data: four, resource: Data("rsrc".utf8), type: "BINA", creator: "hDmp")

    try await Self.upload(folder: album, to: ["Uploads"], by: guest, on: local)
    let arrived = shared.folder.appending(path: "Uploads/Album")
    #expect(try String(contentsOf: arrived.appending(path: "One.txt"), encoding: .utf8) == "one")
    #expect(try String(contentsOf: arrived.appending(path: "Two/Three.txt"), encoding: .utf8) == "three")
    #expect(try Data(contentsOf: arrived.appending(path: "Two/Four.bin")) == four)
    #expect(Self.attribute("com.apple.ResourceFork", of: arrived.appending(path: "Two/Four.bin")) == Data("rsrc".utf8))
    #expect(Self.codes(of: arrived.appending(path: "Two/Four.bin")) == "BINA hDmp")
    #expect(try FileManager.default.contentsOfDirectory(atPath: arrived.appending(component: "Two").path(percentEncoded: false)).sorted() == ["Four.bin", "Three.txt"])

    await Self.settled(local)
    await local.server.writeActivity()
    #expect(try await local.database.statistics(since: .distantPast).uploads == 3)
    let activity = try await local.database.activity(of: nil, limit: 100)
    #expect(activity.contains { $0.kind == .uploaded && $0.transfer?.path == "Uploads/Album" && $0.transfer?.isFolder == true })
  }

  @Test func aFolderUploadThatStopsIsPickedUpOnlyByWhoeverStartedIt() async throws {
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
    let here = try SharedFolder()
    let two = Self.bytes(120_000)
    let one = try HotlineFlattenedFile(file: try here.file("Album/One.txt", "one"))
    let partly = try HotlineFlattenedFile(file: try here.file("Album/Two.bin", data: two))
    let album = here.folder.appending(component: "Album")

    // Ada's, which stops partway through its second file.
    addresses.current = "10.0.0.1"
    let reference = try #require(try await ada.client.uploadFolder(name: "Album", path: ["Uploads"], fileCount: 2, totalSize: 200_000))
    let socket = try await Self.transfer(reference, on: local)
    #expect(try await socket.read(2) == HotlineServer.folderAction(.nextFile))
    try await socket.write(ServerAuditTests.folderItem(["One.txt"], isFolder: false))
    #expect(try await socket.read(2) == HotlineServer.folderAction(.sendFile))
    var size = Data()
    size.append(UInt32(one.size), endian: .big)
    try await socket.write(size)
    try await one.send(over: socket) { _, _ in }
    #expect(try await socket.read(2) == HotlineServer.folderAction(.nextFile))
    try await socket.write(ServerAuditTests.folderItem(["Two.bin"], isFolder: false))
    #expect(try await socket.read(2) == HotlineServer.folderAction(.sendFile))
    var start = Data()
    start.append(UInt32(partly.size), endian: .big)
    start.append(HotlineFileHeader(forkCount: partly.forkCount).data())
    start.append(HotlineFileForkHeader(type: HotlineFileForkType.info.rawValue, dataSize: UInt32(partly.info.count)).data())
    start.append(partly.info)
    start.append(HotlineFileForkHeader(type: HotlineFileForkType.data.rawValue, dataSize: UInt32(two.count)).data())
    try await socket.write(start + two.prefix(50_000))
    await socket.close()
    await Self.settled(local)
    // Marked as hers until all of it's in.
    let arrived = shared.folder.appending(path: "Uploads/Album")
    #expect(Self.attribute(HotlineServerShare.uploaderName, of: arrived) == Data("address 10.0.0.1".utf8))

    // Not Bea's to add to, whether or not she asks to pick it up.
    addresses.current = "10.0.0.2"
    for resuming in [true, false] {
      await ServerFilesTests.expect("Something with that name is already there.") {
        _ = try await bea.client.uploadFolder(name: "Album", path: ["Uploads"], fileCount: 2, totalSize: 200_000, resuming: resuming)
      }
    }

    // Ada picks it up where it stopped: what's there is passed by, and the rest of what's partly
    // there is asked for.
    addresses.current = "10.0.0.1"
    let again = try #require(try await ada.client.uploadFolder(name: "Album", path: ["Uploads"], fileCount: 2, totalSize: 200_000, resuming: true))
    let resumed = try await Self.transfer(again, on: local)
    #expect(try await resumed.read(2) == HotlineServer.folderAction(.nextFile))
    try await resumed.write(ServerAuditTests.folderItem(["One.txt"], isFolder: false))
    #expect(try await resumed.read(2) == HotlineServer.folderAction(.nextFile))
    try await resumed.write(ServerAuditTests.folderItem(["Two.bin"], isFolder: false))
    let resumeData = HotlineServerFlattened.resumeData(HotlineFileResumeData(dataOffset: 50_000))
    var asked = HotlineServer.folderAction(.resumeFile)
    asked.append(contentsOf: [UInt8](UInt16(resumeData.count), endian: .big))
    asked.append(resumeData)
    #expect(try await resumed.read(asked.count) == asked)
    // Stopped again, it's still hers, and she finishes it with Hotline's own client.
    await resumed.close()
    await Self.settled(local)
    #expect(Self.attribute(HotlineServerShare.uploaderName, of: arrived) == Data("address 10.0.0.1".utf8))
    try await Self.upload(folder: album, to: ["Uploads"], by: ada, on: local, resuming: true)
    await Self.settled(local)
    #expect(try String(contentsOf: arrived.appending(path: "One.txt"), encoding: .utf8) == "one")
    #expect(try Data(contentsOf: arrived.appending(path: "Two.bin")) == two)
    #expect(try FileManager.default.contentsOfDirectory(atPath: arrived.path(percentEncoded: false)).sorted() == ["One.txt", "Two.bin"])
    #expect(try await Self.entry(for: "Uploads/Album", on: local)?.transfer?.status == .finished)

    // Finished, it's not marked, and no one's to add to, not even hers, nor to make again empty.
    #expect(Self.attribute(HotlineServerShare.uploaderName, of: arrived) == nil)
    await ServerFilesTests.expect("Something with that name is already there.") {
      _ = try await ada.client.uploadFolder(name: "Album", path: ["Uploads"], fileCount: 2, totalSize: 200_000, resuming: true)
    }
    await ServerFilesTests.expect("Something with that name is already there.") {
      _ = try await ada.client.uploadFolder(name: "Album", path: ["Uploads"], fileCount: 0, totalSize: 0)
    }
  }

  @Test func aFolderUploadThatStoppedIsOnlyPickedUpForAWeek() throws {
    let shared = try SharedFolder()
    try shared.file("Album/One.txt")
    try shared.file("Hidden/One.txt")
    try shared.file("Unmarked/One.txt")
    for name in ["Album", "Hidden"] {
      Self.mark(shared.folder.appending(component: name), as: "address 10.0.0.1")
    }
    ServerShareIndexTests.setFinderInfo(of: shared.folder.appending(component: "Hidden"), flags: 0x40)
    func folder(_ name: String) throws -> HotlineServerShare.Open {
      try #require(HotlineServerShare.Open(open(shared.folder.appending(component: name).path(percentEncoded: false), O_RDONLY | O_DIRECTORY)))
    }
    let ada = HotlineServerShare.Asker(access: [], person: "address 10.0.0.1")
    let bea = HotlineServerShare.Asker(access: [], person: "address 10.0.0.2")

    #expect(HotlineServerShare.isUnfinished(try folder("Album"), by: ada))
    // Only hers, and only for a week from when it was last worked on.
    #expect(!HotlineServerShare.isUnfinished(try folder("Album"), by: bea))
    #expect(!HotlineServerShare.isUnfinished(try folder("Album"), by: ada, now: .now.addingTimeInterval(8 * 86_400)))
    // Never one Finder hides, nor one no one marked, as with one made in Finder.
    #expect(!HotlineServerShare.isUnfinished(try folder("Hidden"), by: ada))
    #expect(!HotlineServerShare.isUnfinished(try folder("Unmarked"), by: ada))
    // Nor one marked with no one, even for someone who somehow has no name.
    Self.mark(shared.folder.appending(component: "Unmarked"), as: "")
    #expect(!HotlineServerShare.isUnfinished(try folder("Unmarked"), by: HotlineServerShare.Asker(access: [])))
  }

  @Test func anUnfinishedUploadNoOneMarkedIsntShownOrPickedUpButIsReplaced() async throws {
    let shared = try SharedFolder()
    try shared.file("Uploads/.Old.bin.hotline-upload", data: Self.bytes(1_000))
    Self.mark(try shared.file("Uploads/.Theirs.bin.hotline-upload", data: Self.bytes(1_000)), as: "address 10.0.0.9")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    // Someone else's is shown, as it's theirs to pick up, but one no one marked isn't.
    let listed = try await guest.client.getFileList(path: ["Uploads"])
    #expect(listed.map(\.name) == ["Theirs.bin"] && listed.first?.type == "HTft")
    // Neither is picked up by anyone else.
    await ServerFilesTests.expect("That file or folder can't be found.") {
      _ = try await guest.client.uploadFile(name: "Old.bin", path: ["Uploads"], size: 0, resuming: true)
    }
    await ServerFilesTests.expect("Something with that name is already there.") {
      _ = try await guest.client.uploadFile(name: "Theirs.bin", path: ["Uploads"], size: 0, resuming: true)
    }
    await ServerFilesTests.expect("Something with that name is already there.") {
      _ = try await guest.client.uploadFile(name: "Theirs.bin", path: ["Uploads"], size: 1_000)
    }

    // A new one of the name of one no one marked takes its place.
    let here = try SharedFolder()
    let body = Self.bytes(3_000)
    try await Self.upload(try here.file("Old.bin", data: body), as: "Old.bin", to: ["Uploads"], by: guest, on: local)
    #expect(try Data(contentsOf: shared.folder.appending(path: "Uploads/Old.bin")) == body)
    let left = try FileManager.default.contentsOfDirectory(atPath: shared.folder.appending(component: "Uploads").path(percentEncoded: false))
    #expect(left.sorted() == [".Theirs.bin.hotline-upload", "Old.bin"])
  }

  @Test func aFolderUploadsNamesStayInsideIt() async throws {
    let shared = try SharedFolder()
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Uploads"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    for names in [["..", "Escaped.txt"], [".hidden"], [""]] {
      let reference = try #require(try await guest.client.uploadFolder(name: "Sneaky \(names.count)\(names[0].count)", path: ["Uploads"], fileCount: 1, totalSize: 100))
      let socket = try await Self.transfer(reference, on: local)
      #expect(try await socket.read(2) == HotlineServer.folderAction(.nextFile))
      var body = Data([0, 0])
      body.append(UInt16(names.count), endian: .big)
      for name in names {
        body.append(contentsOf: [0, 0, UInt8(name.utf8.count)])
        body.append(Data(name.utf8))
      }
      var header = Data()
      header.append(UInt16(body.count), endian: .big)
      try await socket.write(header + body)
      #expect(await Self.readAll(socket).isEmpty)
    }
    #expect(!FileManager.default.fileExists(atPath: shared.folder.appending(path: "Escaped.txt").path(percentEncoded: false)))
    #expect(!FileManager.default.fileExists(atPath: shared.folder.appending(path: "Uploads/Escaped.txt").path(percentEncoded: false)))
    #expect(await eventually { await local.server.offers.isEmpty ? true : nil } == true)
  }

  // MARK: - In the Activity

  @Test func aTransferIsOneEntryFromWhenItsAskedForToHowItEnded() async throws {
    let shared = try SharedFolder()
    try shared.file("Big.bin", data: Self.bytes(2_000_000))
    try shared.file("Small.txt", data: Self.bytes(1_000))
    let local = try await Self.serve(shared) { $0.files.downloads.bytesPerSecondPerPerson = 100_000 }
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    // Noted as soon as it's asked for.
    let offered = try #require(try await ada.client.downloadFile(name: "Big.bin", path: []))
    var entry = try #require(try await Self.entry(for: "Big.bin", on: local))
    #expect(entry.kind == .downloaded)
    #expect(entry.name == "Ada")
    #expect(entry.ended == nil)
    #expect(entry.transfer?.status == .asked)
    #expect(entry.transfer?.size == 2_000_000)

    // Then going, and once the host cancels it, ended, by them, with how much went.
    let socket = try await Self.transfer(offered.referenceNumber, on: local)
    let going = try #require(await eventually { await local.server.transfers().first { $0.done > 0 } })
    entry = try #require(try await Self.entry(for: "Big.bin", on: local))
    #expect(entry.transfer?.status == .going)
    await local.server.cancelTransfer(going.id)
    _ = await Self.readAll(socket)
    await Self.settled(local)
    entry = try #require(try await Self.entry(for: "Big.bin", on: local))
    #expect(entry.ended != nil)
    #expect(entry.transfer?.status == .cancelled)
    #expect(entry.actor == HotlineServerVisitor.host)
    #expect((entry.transfer?.done ?? 0) > 0)
    #expect((entry.transfer?.done ?? 0) < Int64(offered.transferSize))

    // One whose connection closes partway stopped, as they cancelled it, or lost their way here.
    let again = try #require(try await ada.client.downloadFile(name: "Big.bin", path: []))
    let closing = try await Self.transfer(again.referenceNumber, on: local)
    _ = try await closing.read(upTo: 1_000)
    await closing.close()
    await Self.settled(local)
    entry = try #require(try await Self.entry(for: "Big.bin", on: local))
    #expect(entry.transfer?.status == .stopped)
    #expect(entry.actor == nil)

    // And one that finishes, finished, with all of it.
    let small = try #require(try await ada.client.downloadFile(name: "Small.txt", path: []))
    let here = try SharedFolder()
    _ = try await Self.download(small, from: local, to: here.folder.appending(component: "Small.txt"))
    await Self.settled(local)
    entry = try #require(try await Self.entry(for: "Small.txt", on: local))
    #expect(entry.transfer?.status == .finished)
    #expect(entry.transfer?.done == 1_000)
    #expect(entry.transfer?.size == 1_000)
    #expect(try await local.database.activity(of: nil, limit: 100).count { $0.transfer?.path == "Small.txt" } == 1)
  }

  @Test func someonesInfoListsTheirTransfersButNotWhatsInADropBox() async throws {
    let shared = try SharedFolder()
    try shared.file("Big.bin", data: Self.bytes(2_000_000))
    try shared.file("Small.txt", data: Self.bytes(1_000))
    try FileManager.default.createDirectory(at: shared.folder.appending(component: "Drop Box"), withIntermediateDirectories: true)
    let local = try await Self.serve(shared) {
      $0.files.downloads = .init(atOnce: 0, atOncePerPerson: 1)
      $0.files.downloads.bytesPerSecondPerPerson = 50_000
    }
    defer { Task { await local.stop() } }
    try await local.database.insert(HotlineServerAccount(login: "mod", name: "Mod", access: [.canGetClientInfo], password: HotlineServerPassword("pw", iterations: 1_000)))
    let ada = try await local.connect(name: "Ada")
    let host = try await local.connectAsAdmin()
    let mod = try await local.connect(name: "Mod", login: "mod", password: "pw")
    defer { Task { await ada.disconnect(); await host.disconnect(); await mod.disconnect() } }
    let adaID = try await local.userID(of: "Ada")

    // One going, slowly, one waiting its turn behind it, and one about to go into a drop box.
    let big = try #require(try await ada.client.downloadFile(name: "Big.bin", path: []))
    let socket = try await Self.transfer(big.referenceNumber, on: local)
    _ = try await socket.read(upTo: 1_000)
    _ = try #require(try await ada.client.downloadFile(name: "Small.txt", path: []))
    _ = try #require(try await ada.client.uploadFile(name: "Secret.pdf", path: ["Drop Box"], size: 1_000))
    #expect(await eventually { await local.server.offers.values.contains { $0.place == 1 } ? true : nil } == true)
    #expect(await eventually { await local.server.transfers().first { $0.done > 0 } } != nil)

    let seen = try #require(try await host.client.getClientInfoText(for: adaID)).details
    #expect(seen.contains("Downloading:") && seen.contains("Big.bin, ") && seen.contains("% of 2 MB"))
    #expect(seen.contains("Waiting to download:") && seen.contains("Small.txt, 1st in line"))
    #expect(seen.contains("Uploading:") && seen.contains("Drop Box/Secret.pdf, starting"))
    // Someone who can't see into drop boxes sees only that it's going into one.
    let modSees = try #require(try await mod.client.getClientInfoText(for: adaID)).details
    #expect(modSees.contains("Drop Box/…, starting") && !modSees.contains("Secret.pdf"))
    #expect(modSees.contains("Big.bin, "))
    // Though anyone sees their own.
    #expect(try #require(try await ada.client.getClientInfoText(for: adaID)).details.contains("Drop Box/Secret.pdf"))
    await socket.close()
  }

  @Test func transfersThatNeverGoSayWhyTheyEnded() async throws {
    let shared = try SharedFolder()
    for name in ["One.txt", "Two.txt", "Three.txt", "Four.txt"] {
      try shared.file(name, data: Self.bytes(5_000))
    }
    let local = try await Self.serve(shared) { $0.files.downloads.atOncePerPerson = 1 }
    let ada = try await local.connect(name: "Ada")
    let bea = try await local.connect(name: "Bea")

    // Ada's first is her turn, and never picked up; her second waits in line, and she takes it
    // back. Bea asks for one and leaves.
    _ = try await ada.client.downloadFile(name: "One.txt", path: [])
    let second = try #require(try await ada.client.downloadFile(name: "Two.txt", path: []))
    #expect(second.waitingCount == 1)
    await ada.client.killDownload(reference: second.referenceNumber)
    // Nothing's sent back for that, so it's waited for, before what's left is let go.
    #expect(await eventually { try? await Self.entry(for: "Two.txt", on: local)?.transfer?.status == .withdrawn ? true : nil } == true)
    _ = try await bea.client.downloadFile(name: "Three.txt", path: [])
    await bea.disconnect()
    #expect(await eventually { try? await Self.entry(for: "Three.txt", on: local)?.transfer?.status == .left ? true : nil } == true)
    await local.server.dropExpiredOffers(now: .now + .seconds(600))
    #expect(try await Self.entry(for: "One.txt", on: local)?.transfer?.status == .expired)
    #expect(try await Self.entry(for: "Two.txt", on: local)?.transfer?.status == .withdrawn)

    // And one still waiting as the server stops ends with it.
    _ = try await ada.client.downloadFile(name: "Four.txt", path: [])
    await local.stop()
    let entry = try await local.database.activity(of: nil, limit: 100).first { $0.transfer?.path == "Four.txt" }
    #expect(entry?.transfer?.status == .serverStopped)
    #expect(entry?.ended != nil)
  }

  @Test func refusedTransfersAreNotedWithWhyAndCountedWhenTheyKeepComing() async throws {
    let shared = try SharedFolder()
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    var told: String?
    for _ in 0..<3 {
      do {
        _ = try await ada.client.downloadFile(name: "Secret.txt", path: ["Private"])
      } catch HotlineClientError.serverError(_, let message) {
        told = message
      }
    }
    await #expect(throws: HotlineClientError.self) {
      _ = try await ada.client.uploadFile(name: "Notes.txt", path: [], size: 10)
    }
    await local.server.writeActivity()
    let refused = try await local.database.activity(of: nil, limit: 100).filter { $0.kind == .transferRefused }
    let download = try #require(refused.first { $0.refusedTransfer?.isUpload == false })
    #expect(download.refusedTransfer?.path == "Private/Secret.txt")
    #expect(download.refusedTransfer?.reason == told)
    #expect(download.count == 3)
    #expect(download.name == "Ada")
    #expect(refused.contains { $0.refusedTransfer?.isUpload == true && $0.refusedTransfer?.path == "Notes.txt" })
  }

  @Test func theActivitySaysHowEachTransferWent() {
    let ada = HotlineServerVisitor.account("ada")
    func line(_ transfer: HotlineServerActivity.Transfer, kind: HotlineServerActivity.Kind = .downloaded, ended: Bool = true, actor: HotlineServerVisitor.ID? = nil, shownFor shown: HotlineServerVisitor.ID? = ada) -> HostActivityLine {
      let entry = HotlineServerActivity(kind: kind, visitor: ada, ended: ended ? .now : nil, name: "Ada", login: "ada", detail: transfer.detail, actor: actor)
      return HostActivityText.line(for: entry, shownFor: shown)
    }
    let mb = Int64(1_000_000)

    let asked = line(HotlineServerActivity.Transfer(path: "Music/Song.mp3", size: 4 * mb), ended: false)
    #expect(asked.title == "Asked to download “Song.mp3”")
    #expect(asked.subtitle == "In “Music” · 4 MB")
    #expect(line(HotlineServerActivity.Transfer(path: "Song.mp3", size: 4 * mb, status: .going), ended: false).title == "Downloading “Song.mp3”")
    #expect(line(HotlineServerActivity.Transfer(path: "Song.mp3", size: 4 * mb, status: .going), ended: false, shownFor: nil).title == "Ada is downloading “Song.mp3”")

    let finished = line(HotlineServerActivity.Transfer(path: "Song.mp3", done: 4 * mb, size: 4 * mb, status: .finished))
    #expect(finished.title == "Downloaded “Song.mp3”")
    #expect(finished.subtitle == "In the shared folder · 4 MB")
    #expect(line(HotlineServerActivity.Transfer(path: "Song.mp3", done: 4 * mb, size: 4 * mb, status: .finished), shownFor: nil).title == "Ada downloaded “Song.mp3”")

    let cancelled = line(HotlineServerActivity.Transfer(path: "Song.mp3", done: mb, size: 4 * mb, status: .cancelled), actor: HotlineServerVisitor.host)
    #expect(cancelled.title == "Started downloading “Song.mp3”")
    #expect(cancelled.subtitle == "Cancelled by you · In the shared folder · 1 MB of 4 MB")
    #expect(line(HotlineServerActivity.Transfer(path: "Uploads/Album", size: 4 * mb, status: .withdrawn, isFolder: true), kind: .uploaded).title == "Asked to upload the folder “Album”")
    #expect(line(HotlineServerActivity.Transfer(path: "Song.mp3", done: mb, size: 4 * mb, status: .stopped)).subtitle == "Stopped before it finished · In the shared folder · 1 MB of 4 MB")
    #expect(line(HotlineServerActivity.Transfer(path: "Song.mp3", size: 4 * mb, status: .expired)).subtitle == "Not picked up in time · In the shared folder")
    #expect(line(HotlineServerActivity.Transfer(path: "Song.mp3", done: mb, size: 4 * mb, status: .going)).subtitle == "Ended when your server stopped · In the shared folder · 1 MB of 4 MB")
    #expect(line(HotlineServerActivity.Transfer(path: "Cover.jpg", done: 9_000, size: 9_000, status: .finished, isPreview: true)).title == "Previewed “Cover.jpg”")

    let refused = HotlineServerActivity.RefusedTransfer(isUpload: false, path: "Private/Secret.txt", isFolder: false, reason: "That file or folder can't be found.")
    let entry = HotlineServerActivity(kind: .transferRefused, visitor: ada, started: .now.addingTimeInterval(-30), ended: .now, name: "Ada", detail: refused.detail, count: 3)
    let refusal = HostActivityText.line(for: entry, shownFor: nil)
    #expect(refusal.title == "Ada couldn't download “Secret.txt” 3 times")
    #expect(refusal.subtitle == "That file or folder can't be found · In under a minute")
  }

  /// The latest entry in the activity for a download or upload of `path`, once what's waiting is
  /// written.
  static func entry(for path: String, on local: LocalServer) async throws -> HotlineServerActivity? {
    await local.server.writeActivity()
    return try await local.database.activity(of: nil, limit: 200).first { $0.transfer?.path == path }
  }

  // MARK: - Helpers

  /// A server sharing `shared`, with anything else as `configure` has it.
  static func serve(_ shared: SharedFolder, addresses: TestAddresses? = nil, _ configure: (inout HotlineServerConfiguration) -> Void = { _ in }) async throws -> LocalServer {
    let local = try await LocalServer.start(addresses: addresses) {
      $0.files.isOn = true
      configure(&$0)
    }
    await local.server.share(try shared.share())
    return local
  }

  /// Downloads what's been offered with Hotline's own client, to `url`.
  static func download(_ offered: (referenceNumber: UInt32, transferSize: UInt32, fileSize: Int, waitingCount: Int), from local: LocalServer, to url: URL) async throws -> URL {
    let client = HotlineFileDownloadClient(address: "127.0.0.1", port: Int(local.port), reference: offered.referenceNumber, size: offered.transferSize)
    return try await client.download(to: .url(url))
  }

  /// Uploads `url` as `name`, into `path`, with Hotline's own client.
  static func upload(_ url: URL, as name: String, to path: [String], by client: TestClient, on local: LocalServer) async throws {
    let flattened = try HotlineFlattenedFile(file: url)
    let offered = try #require(try await client.client.uploadFile(name: name, path: path, size: UInt32(flattened.size)))
    let upload = try #require(HotlineFileUploadClient(fileURL: url, address: "127.0.0.1", port: Int(local.port), reference: offered.referenceNumber, resume: offered.resume))
    try await upload.upload()
  }

  /// Uploads the folder at `url`, with everything in it, into `path`, with Hotline's own client.
  static func upload(folder url: URL, to path: [String], by client: TestClient, on local: LocalServer, resuming: Bool = false) async throws {
    let (size, count, _) = try #require(FileManager.default.getFolderSize(url))
    let reference = try #require(try await client.client.uploadFolder(name: url.lastPathComponent, path: path, fileCount: count, totalSize: UInt32(clamping: size), resuming: resuming))
    let upload = try #require(HotlineFolderUploadClient(folderURL: url, address: "127.0.0.1", port: Int(local.port), reference: reference))
    try await upload.upload()
  }

  /// Once the server's done with every transfer, as a client can be done with one a moment before,
  /// as soon as it has the last of it.
  static func settled(_ local: LocalServer) async {
    _ = await eventually {
      let (running, offers) = (await local.server.running.count, await local.server.offers.count)
      return running + offers == 0 ? true : nil
    }
  }

  /// A connection to the transfer port for `reference`, saying it's sending `size`, as clients do.
  /// `encrypted` makes it to the encrypted transfer port instead, over TLS.
  static func transfer(_ reference: UInt32, on local: LocalServer, size: UInt32 = 0, encrypted: Bool = false) async throws -> NetSocket {
    let socket = if encrypted {
      try await NetSocket.connect(
        host: "127.0.0.1", port: local.configuration.encryption.port + 1,
        tls: ServerTrust.inspection(address: "127.0.0.1", handshake: ServerTrust.Handshake())
      )
    } else {
      try await NetSocket.connect(host: "127.0.0.1", port: local.port + 1)
    }
    var header = Data("HTXF".utf8)
    header.append(reference, endian: .big)
    header.append(size, endian: .big)
    header.append(UInt32(0), endian: .big)
    try await socket.write(header)
    return socket
  }

  /// Everything that comes over `socket`, until the server's done with it.
  static func readAll(_ socket: NetSocket) async -> Data {
    var data = Data()
    while data.count < 100_000_000, let piece = try? await socket.read(upTo: 65_536) {
      data.append(piece)
    }
    return data
  }

  static func bytes(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 251) })
  }

  /// Marks `url` as an upload of `person`'s that hasn't finished, as the server does.
  nonisolated static func mark(_ url: URL, as person: String) {
    let bytes = Array(person.utf8)
    #expect(setxattr(url.path(percentEncoded: false), HotlineServerShare.uploaderName, bytes, bytes.count, 0, 0) == 0)
  }

  static func attribute(_ name: String, of url: URL) -> Data? {
    let path = url.path(percentEncoded: false)
    let size = getxattr(path, name, nil, 0, 0, 0)
    guard size >= 0 else {
      return nil
    }
    var bytes = [UInt8](repeating: 0, count: size)
    guard getxattr(path, name, &bytes, size, 0, 0) == size else {
      return nil
    }
    return Data(bytes)
  }

  /// Its type and creator, as Finder keeps them, with a space between.
  static func codes(of url: URL) -> String? {
    guard let info = self.attribute("com.apple.FinderInfo", of: url), info.count >= 8 else {
      return nil
    }
    return String(decoding: info.prefix(4), as: UTF8.self) + " " + String(decoding: info.dropFirst(4).prefix(4), as: UTF8.self)
  }

  static func comment(of url: URL) -> String? {
    self.attribute("com.apple.metadata:kMDItemFinderComment", of: url).flatMap {
      try? PropertyListSerialization.propertyList(from: $0, format: nil) as? String
    }
  }
}

extension SharedFolder {
  /// Makes a file at `path`, and the folders to it, with `data` in it, and a resource fork, type
  /// and creator, and Finder comment, as asked.
  @discardableResult
  func file(_ path: String, data: Data, resource: Data? = nil, type: String? = nil, creator: String? = nil, comment: String? = nil) throws -> URL {
    let url = self.folder.appending(path: path)
    let file = url.path(percentEncoded: false)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    if let resource {
      _ = resource.withUnsafeBytes { setxattr(file, "com.apple.ResourceFork", $0.baseAddress, resource.count, 0, 0) }
    }
    if let type, let creator {
      var info = [UInt8](repeating: 0, count: 32)
      info.replaceSubrange(0..<4, with: Array(type.utf8.prefix(4)))
      info.replaceSubrange(4..<8, with: Array(creator.utf8.prefix(4)))
      _ = setxattr(file, "com.apple.FinderInfo", &info, 32, 0, 0)
    }
    if let comment {
      let plist = try PropertyListSerialization.data(fromPropertyList: comment, format: .binary, options: 0)
      _ = plist.withUnsafeBytes { setxattr(file, "com.apple.metadata:kMDItemFinderComment", $0.baseAddress, plist.count, 0, 0) }
    }
    return url
  }
}
