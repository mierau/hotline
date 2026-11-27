// TransferResumeTests

import Testing
import Foundation
import Network
import NetSocket
@testable import Hotline

/// Uploads as servers take them: a data fork always and a resource fork only when there's one, with
/// sizes that say exactly what's sent, and, when a server has part of a file from an upload that
/// didn't finish, only the rest of it, from where the server says, as the 1.9 server and Mobius ask.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct TransferResumeTests {

  // MARK: - Resume data

  @Test func resumeDataAsMobiusSendsIt() {
    // Only the data fork's
    let data = Self.resumeData(forks: [("DATA", 600)])
    #expect(HotlineFileResumeData(from: data) == HotlineFileResumeData(dataOffset: 600))
  }

  @Test func resumeDataAsClassicMacServersSendIt() {
    let data = Self.resumeData(forks: [("DATA", 600), ("MACR", 20)])
    #expect(HotlineFileResumeData(from: data) == HotlineFileResumeData(dataOffset: 600, resourceOffset: 20))
  }

  @Test func resumeDataThatSaysItHasMoreForksThanItDoes() {
    // As 1.9's Windows server sends it: two forks, it says, and one there.
    let data = Self.resumeData(forks: [("DATA", 600)], count: 2)
    #expect(HotlineFileResumeData(from: data) == HotlineFileResumeData(dataOffset: 600))
    // And as bytes in a transaction's field
    #expect(HotlineFileResumeData(from: [UInt8](data)) == HotlineFileResumeData(dataOffset: 600))
  }

  @Test func resumeDataThatIsNot() {
    #expect(HotlineFileResumeData(from: Data()) == nil)
    #expect(HotlineFileResumeData(from: Data(count: 74)) == nil)
    var flattened = Self.resumeData(forks: [("DATA", 600)])
    flattened.replaceSubrange(0..<4, with: Data("FILP".utf8))
    #expect(HotlineFileResumeData(from: flattened) == nil)
  }

  @Test func resumeDataForADownloadIsAsItWas() {
    // Both forks, the data fork from where the download picks up, as downloads have always sent it.
    var expected = Data("RFLT".utf8)
    expected.append(contentsOf: [0x00, 0x01])
    expected.append(Data(count: 34))
    expected.append(contentsOf: [0x00, 0x02])
    expected.append(Data("DATA".utf8))
    expected.append(contentsOf: [0x01, 0x02, 0x03, 0x04])
    expected.append(Data(count: 8))
    expected.append(Data("MACR".utf8))
    expected.append(Data(count: 12))
    #expect(HotlineFileResumeData(dataOffset: 0x01020304).data() == expected)
  }

  // MARK: - Files as they're sent

  @Test func aFileWithOnlyADataFork() throws {
    let folder = try Self.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = try Self.file("Notes.txt", in: folder, data: Data("hello".utf8))

    let file = try HotlineFlattenedFile(file: url)
    #expect(file.forkCount == 2)
    #expect(file.dataToSend == 5)
    #expect(file.size == 24 + 16 + file.info.count + 16 + 5)
    #expect(file.size == file.wholeSize)
    #expect(file.alreadySent == 0)
    #expect(FileManager.default.getFlattenedFileSize(url) == UInt64(file.size))
  }

  @Test func aFileWithOnlyAResourceFork() throws {
    let folder = try Self.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = try Self.file("Chicago", in: folder, data: Data(), resource: Data(repeating: 0xAB, count: 50))

    let file = try HotlineFlattenedFile(file: url)
    #expect(file.forkCount == 3)
    #expect(file.dataToSend == 0)
    #expect(file.resourceToSend == 50)
    // An empty data fork still has its header.
    #expect(file.size == 24 + 16 + file.info.count + 16 + 0 + 16 + 50)
  }

  @Test func pickingUpWhereTheServerHasItUpTo() throws {
    let folder = try Self.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = try Self.file("Song.mp3", in: folder, data: Self.pattern(1000), resource: Data(repeating: 1, count: 50))

    let file = try HotlineFlattenedFile(file: url, resumingFrom: HotlineFileResumeData(dataOffset: 600))
    #expect(file.dataToSend == 400)
    // Mobius says nothing of the resource fork, so all of it goes.
    #expect(file.resourceToSend == 50)
    #expect(file.alreadySent == 600)
    #expect(file.size == file.wholeSize - 600)

    // A server saying it has more than there is gets none of it again, rather than a crash.
    let past = try HotlineFlattenedFile(file: url, resumingFrom: HotlineFileResumeData(dataOffset: 5000, resourceOffset: 5000))
    #expect(past.dataToSend == 0)
    #expect(past.resourceToSend == 0)
    #expect(past.size == past.wholeSize - 1050)
  }

  @Test func filesTooLargeToSendAreSaidToBe() throws {
    let folder = try Self.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    // Sparse, so nothing's written: over 4 GB, and just under, but over once its headers are added.
    let movie = try Self.sparseFile("Movie.mov", in: folder, size: 4_300_000_000)
    let almost = try Self.sparseFile("Almost.dmg", in: folder, size: UInt64(UInt32.max) - 10)
    let small = try Self.file("Small.txt", in: folder, data: Data("small".utf8))

    #expect(throws: HotlineTransferClientError.tooLarge) {
      try HotlineFlattenedFile(file: movie)
    }
    #expect(throws: HotlineTransferClientError.tooLarge) {
      try HotlineFlattenedFile(file: almost)
    }
    #expect(FileManager.default.getFlattenedFileSize(movie) == nil)

    let sizes = try #require(FileManager.default.getFolderSize(folder))
    #expect(sizes.tooLarge != nil)
    #expect(sizes.count == 1)
    #expect(sizes.size == FileManager.default.getFlattenedFileSize(small))
  }

  // MARK: - Folder uploads

  @Test func aFolderUploadPicksUpWhereTheServerHasAFileUpTo() async throws {
    let folder = try Self.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let album = folder.appending(component: "Album")
    try FileManager.default.createDirectory(at: album, withIntermediateDirectories: false)
    let song = Self.pattern(1000)
    let resource = Data(repeating: 0xAB, count: 50)
    try Self.file("Song.mp3", in: album, data: song)
    try Self.file("Chicago", in: album, data: Data(), resource: resource)
    try Self.file("Done.txt", in: album, data: Data("done".utf8))

    // As Mobius and the 1.9 server go: ask for the first item, then for each file, skip it, pick it
    // up, or take it, and ask for the next.
    let server = try await TransferServer.start { socket -> [String: Flattened] in
      let header = try await socket.read(16)
      #expect(header.prefix(4) == Data("HTXF".utf8))
      #expect(header.read(UInt32.self, at: 4) == 7)
      #expect(header.read(UInt16.self, at: 12) == 1)
      var received: [String: Flattened] = [:]
      try await socket.write(HotlineFolderAction.nextFile.rawValue)
      for _ in 0..<3 {
        let headerSize = try await socket.read(UInt16.self)
        let item = try await socket.read(Int(headerSize))
        let name = Self.lastName(in: item)
        switch name {
        case "Done.txt":
          // All there already
          try await socket.write(HotlineFolderAction.nextFile.rawValue)
          continue
        case "Song.mp3":
          // 600 bytes of it there already
          let resume = Self.resumeData(forks: [("DATA", 600)])
          try await socket.write(HotlineFolderAction.resumeFile.rawValue)
          try await socket.write(UInt16(resume.count))
          try await socket.write(resume)
        default:
          try await socket.write(HotlineFolderAction.sendFile.rawValue)
        }
        let size = try await socket.read(UInt32.self)
        let flattened = try await socket.read(Int(size))
        received[name] = Flattened(flattened)
        try await socket.write(HotlineFolderAction.nextFile.rawValue)
      }
      // Until the client hangs up
      _ = try? await socket.read(1)
      return received
    }

    let upload = try #require(HotlineFolderUploadClient(folderURL: album, address: "127.0.0.1", port: server.serverPort, reference: 7))
    try await upload.upload()
    let received = try await server.result()

    #expect(received["Done.txt"] == nil)

    let resumed = try #require(received["Song.mp3"])
    #expect(resumed.forkCount == 2)
    #expect(resumed.forks.map(\.type) == ["INFO", "DATA"])
    #expect(resumed.forks.last?.data == song.dropFirst(600))

    let classic = try #require(received["Chicago"])
    #expect(classic.forkCount == 3)
    #expect(classic.forks.map(\.type) == ["INFO", "DATA", "MACR"])
    #expect(classic.forks[1].data.isEmpty)
    #expect(classic.forks[2].data == resource)
  }

  // MARK: - File uploads

  @Test func aFileUploadPicksUpWhereTheServerHasItUpTo() async throws {
    let folder = try Self.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let song = Self.pattern(1000)
    let url = try Self.file("Song.mp3", in: folder, data: song)

    let server = try await TransferServer.start(Self.receiveUpload)
    let upload = try #require(HotlineFileUploadClient(fileURL: url, address: "127.0.0.1", port: server.serverPort, reference: 9, resume: HotlineFileResumeData(dataOffset: 600)))
    try await upload.upload()
    let received = try #require(try await server.result())

    #expect(received.forks.map(\.type) == ["INFO", "DATA"])
    #expect(received.forks.last?.data == song.dropFirst(600))
  }

  @Test func filesWithOnlyAResourceForkUpload() async throws {
    let folder = try Self.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let resource = Data(repeating: 0xCD, count: 300)
    let url = try Self.file("Chicago", in: folder, data: Data(), resource: resource)

    let server = try await TransferServer.start(Self.receiveUpload)
    let upload = try #require(HotlineFileUploadClient(fileURL: url, address: "127.0.0.1", port: server.serverPort, reference: 10))
    try await upload.upload()
    let received = try #require(try await server.result())

    #expect(received.forkCount == 3)
    #expect(received.forks.map(\.type) == ["INFO", "DATA", "MACR"])
    #expect(received.forks[1].data.isEmpty)
    #expect(received.forks[2].data == resource)
  }

  @Test func emptyFilesUpload() async throws {
    let folder = try Self.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = try Self.file("Empty", in: folder, data: Data())

    let server = try await TransferServer.start(Self.receiveUpload)
    let upload = try #require(HotlineFileUploadClient(fileURL: url, address: "127.0.0.1", port: server.serverPort, reference: 11))
    try await upload.upload()
    let received = try #require(try await server.result())

    #expect(received.forkCount == 2)
    #expect(received.forks.map(\.type) == ["INFO", "DATA"])
    #expect(received.forks[1].data.isEmpty)
  }

  // MARK: - Requests

  @Test func uploadsSayHowBigTheyAre() throws {
    let request = try HotlineClient.uploadFileRequest(id: 1, name: "Song.mp3", path: ["Uploads"], size: 1234, resuming: false)
    #expect(request.type == .uploadFile)
    #expect(request.getField(type: .transferSize)?.getUInt32() == 1234)
    #expect(request.getField(type: .fileTransferOptions) == nil)
  }

  @Test func uploadsThatPickUpAskToResume() throws {
    // As the 1.9 client asks: option 1, and no size, as what's left is the server's to work out.
    let request = try HotlineClient.uploadFileRequest(id: 1, name: "Song.mp3", path: ["Uploads"], size: 1234, resuming: true)
    #expect(request.getField(type: .fileTransferOptions)?.getUInt32() == 1)
    #expect(request.getField(type: .transferSize) == nil)

    let folder = try HotlineClient.uploadFolderRequest(id: 2, name: "Album", path: [], fileCount: 3, totalSize: 5000, resuming: true)
    #expect(folder.type == .uploadFolder)
    #expect(folder.getField(type: .fileTransferOptions)?.getUInt32() == 1)
    #expect(folder.getField(type: .transferSize)?.getUInt32() == 5000)
    #expect(folder.getField(type: .folderItemCount)?.getUInt16() == 3)

    let fresh = try HotlineClient.uploadFolderRequest(id: 3, name: "Album", path: [], fileCount: 3, totalSize: 5000, resuming: false)
    #expect(fresh.getField(type: .fileTransferOptions) == nil)
  }

  @Test func cancellingADownloadInLineSaysWhichOne() {
    let request = HotlineClient.killDownloadRequest(id: 4, reference: 0x0A0B0C0D)
    #expect(request.type.rawValue == 214)
    #expect(request.getField(type: .referenceNumber)?.getUInt32() == 0x0A0B0C0D)
  }

  // MARK: - What's on the server

  @Test func unfinishedUploadsAreTheOnesServersMarkSo() {
    let files = [
      FileInfo(hotlineFile: HotlineFile(type: "MPG3", creator: "hook", fileSize: 1000, fileName: "Other.mp3")),
      FileInfo(hotlineFile: HotlineFile(type: "HTft", creator: "HTLC", fileSize: 600, fileName: "Song.mp3")),
      FileInfo(hotlineFile: HotlineFile(type: "HTft", creator: "HTLC", fileSize: 10, fileName: "Movie.mov.hpf")),
    ]
    #expect(HotlineState.unfinishedUpload(named: "Song.mp3", in: files)?.fileSize == 600)
    // From a Windows server, with ".hpf" after its name
    #expect(HotlineState.unfinishedUpload(named: "Movie.mov", in: files)?.name == "Movie.mov.hpf")
    // One that's all there isn't, nor one that isn't there.
    #expect(HotlineState.unfinishedUpload(named: "Other.mp3", in: files) == nil)
    #expect(HotlineState.unfinishedUpload(named: "New.mp3", in: files) == nil)
  }

  @Test func incompleteFilesAreToldApartAndCantBeLookedAt() {
    let incomplete = FileInfo(hotlineFile: HotlineFile(type: "HTft", creator: "HTLC", fileSize: 600, fileName: "Report.pdf"))
    let finished = FileInfo(hotlineFile: HotlineFile(type: "PDF ", creator: "CARO", fileSize: 600, fileName: "Report.pdf"))
    #expect(incomplete.isIncomplete && !finished.isIncomplete)
    // Only by its codes, both of them, and never a folder.
    #expect(!FileInfo(hotlineFile: HotlineFile(type: "HTft", creator: "ttxt", fileSize: 600, fileName: "Odd.pdf")).isIncomplete)
    #expect(!FileInfo(hotlineFile: HotlineFile(type: "fldr", creator: "", fileSize: 3, fileName: "Album")).isIncomplete)
    // Not looked at, though one all there of the same name is.
    #expect(!incomplete.isPreviewable && finished.isPreviewable)
    // One that's only begun is incomplete, with nothing yet, rather than unavailable.
    let begun = FileInfo(hotlineFile: HotlineFile(type: "HTft", creator: "HTLC", fileSize: 0, fileName: "Song.mp3"))
    #expect(begun.isIncomplete && !begun.isUnavailable)
    #expect(FileInfo(hotlineFile: HotlineFile(type: "TEXT", creator: "ttxt", fileSize: 0, fileName: "Empty.txt")).isUnavailable)
  }

  @Test func foldersOfTheSameNameAreFound() {
    let files = [
      FileInfo(hotlineFile: HotlineFile(type: "fldr", creator: "", fileSize: 3, fileName: "Album")),
      FileInfo(hotlineFile: HotlineFile(type: "TEXT", creator: "ttxt", fileSize: 3, fileName: "Notes")),
    ]
    #expect(HotlineState.hasFolder(named: "Album", in: files))
    #expect(!HotlineState.hasFolder(named: "Notes", in: files))
    #expect(!HotlineState.hasFolder(named: "Photos", in: files))
  }

  // MARK: - Finder comments

  @Test func finderCommentsGoBothWays() throws {
    let folder = try Self.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let original = try Self.file("Song.mp3", in: folder, data: Data("x".utf8))
    try FileManager.default.setFinderComment("From the Mobius Strip", on: original)
    #expect(try FileManager.default.getFinderComment(original) == "From the Mobius Strip")

    // As an upload sends it, and a download reads it
    let info = try #require(HotlineFileInfoFork(file: original)?.data())
    let fork = try #require(HotlineFileInfoFork(from: info))
    #expect(fork.comment == "From the Mobius Strip")

    let downloaded = try FileManager.default.createHotlineFile(at: folder.appending(component: "Copy.mp3"), infoFork: fork)
    try downloaded.handle.close()
    #expect(try FileManager.default.getFinderComment(downloaded.url) == "From the Mobius Strip")
  }

  // MARK: - Servers

  /// Takes a file upload as servers do: its header, then as much as that says, after which it
  /// hangs up.
  nonisolated static func receiveUpload(_ socket: NetSocket) async throws -> Flattened? {
    let header = try await socket.read(16)
    #expect(header.prefix(4) == Data("HTXF".utf8))
    let size = header.read(UInt32.self, at: 8) ?? 0
    let flattened = try await socket.read(Int(size))
    return Flattened(flattened)
  }

  /// The last name in a folder upload's item header, after whether it's a folder and how many names
  /// there are, each after two reserved bytes and its length.
  nonisolated static func lastName(in item: Data) -> String {
    var offset = 4
    var name = ""
    while offset + 3 <= item.count {
      let start = item.startIndex + offset + 3
      let length = Int(item[start - 1])
      name = String(decoding: item[start..<min(start + length, item.endIndex)], as: UTF8.self)
      offset += 3 + length
    }
    return name
  }

  /// Resume data as a server sends it, saying it has `count` forks, or as many as there are
  nonisolated static func resumeData(forks: [(String, UInt32)], count: UInt16? = nil) -> Data {
    var data = Data("RFLT".utf8)
    data.append(contentsOf: [0x00, 0x01])
    data.append(Data(count: 34))
    let count = count ?? UInt16(forks.count)
    data.append(contentsOf: [UInt8(count >> 8), UInt8(count & 0xFF)])
    for (fork, offset) in forks {
      data.append(Data(fork.utf8))
      data.append(contentsOf: [UInt8(offset >> 24), UInt8((offset >> 16) & 0xFF), UInt8((offset >> 8) & 0xFF), UInt8(offset & 0xFF)])
      data.append(Data(count: 8))
    }
    return data
  }

  // MARK: - Files

  nonisolated static func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(component: "TransferResumeTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @discardableResult
  nonisolated static func file(_ name: String, in folder: URL, data: Data, resource: Data? = nil) throws -> URL {
    let url = folder.appending(component: name)
    try data.write(to: url)
    if let resource {
      try resource.write(to: url.urlForResourceFork())
    }
    return url
  }

  /// A file that says it's `size` bytes, with nothing written
  nonisolated static func sparseFile(_ name: String, in folder: URL, size: UInt64) throws -> URL {
    let url = try self.file(name, in: folder, data: Data())
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: size)
    try handle.close()
    return url
  }

  /// Bytes that differ from one place to the next, so a part of it from the wrong place shows
  nonisolated static func pattern(_ count: Int) -> Data {
    Data((0..<count).map { UInt8($0 % 251) })
  }
}

/// A flattened file object as a server reads one: the forks its header says follow, then each fork
struct Flattened: Sendable {
  struct Fork: Sendable {
    let type: String
    let data: Data
  }

  var forkCount: UInt16
  var forks: [Fork] = []

  /// Nil for anything but exactly one flattened file object
  init?(_ bytes: Data) {
    guard bytes.count >= 24,
          bytes.read(UInt32.self, at: 0) == "FILP".fourCharCode(),
          let forkCount = bytes.read(UInt16.self, at: 22)
    else {
      return nil
    }
    self.forkCount = forkCount
    var offset = 24
    while offset < bytes.count {
      guard let type = bytes.read(UInt32.self, at: offset),
            let size = bytes.read(UInt32.self, at: offset + 12),
            offset + 16 + Int(size) <= bytes.count
      else {
        return nil
      }
      let start = bytes.startIndex + offset + 16
      self.forks.append(Fork(type: type.fourCharCode(), data: Data(bytes[start..<(start + Int(size))])))
      offset += 16 + Int(size)
    }
    guard self.forks.count == Int(forkCount) else {
      return nil
    }
  }
}

/// A server's transfer port on this Mac, for one connection, which `serve` answers
struct TransferServer<Served: Sendable> {
  let listener: NetSocket.Listener
  let served: Task<Served, Error>

  /// The port to tell a client the server's on, as transfers go to the one after it
  var serverPort: Int {
    Int(self.listener.port) - 1
  }

  static func start(_ serve: @escaping @Sendable (NetSocket) async throws -> Served) async throws -> TransferServer {
    let listener = try await NetSocket.listen(interface: .loopback)
    let served = Task {
      var sockets = listener.makeAsyncIterator()
      guard let socket = await sockets.next() else {
        throw CancellationError()
      }
      do {
        let value = try await serve(socket)
        await socket.close()
        return value
      }
      catch {
        await socket.close()
        throw error
      }
    }
    return TransferServer(listener: listener, served: served)
  }

  /// What it served, once it's done, after which it stops listening
  func result() async throws -> Served {
    let served = await self.served.result
    await self.listener.stop()
    return try served.get()
  }
}
