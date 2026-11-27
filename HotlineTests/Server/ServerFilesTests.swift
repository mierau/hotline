import Darwin
import Foundation
import Testing
@testable import Hotline

/// Sharing files: what's listed, what's reached, and what's changed, as Hotline's own client sees
/// it, and what can't be reached at all, however it's asked for.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerFilesTests {
  // MARK: - Looking

  @Test func listingsShowWhatsSharedAsClassicServersDo() async throws {
    let shared = try SharedFolder()
    try shared.file("Read Me.txt", "Welcome")
    try shared.file("Pictures/One.jpg")
    try shared.file("Pictures/Two.png")
    try shared.file("a:b.txt")
    try shared.file(".secret")
    try shared.file("Icon\r")
    try shared.file("Hidden by Finder.txt", invisible: true)
    ServerTransfersTests.mark(try shared.file(".Movie.mov.hotline-upload", "Half a mov"), as: "address 10.0.0.9")
    try shared.pipe("Pipe")
    try shared.link("Link", to: "Pictures")
    try shared.link("Escape", to: "/private/etc")
    try shared.link("Nowhere", to: "Gone")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let files = try await guest.client.getFileList()
    // Sorted as Finder sorts, with ":" on disk shown as "/", and an upload that hasn't finished
    // under the name it'll have. Nothing hidden, no pipe, and no link leading out or nowhere.
    #expect(files.map(\.name) == ["a/b.txt", "Link", "Movie.mov", "Pictures", "Read Me.txt"])
    let pictures = try #require(files.first { $0.name == "Pictures" })
    #expect(pictures.isFolder && pictures.type == "fldr" && pictures.fileSize == 2)
    let link = try #require(files.first { $0.name == "Link" })
    #expect(link.isFolder && link.fileSize == 2)
    let readMe = try #require(files.first { $0.name == "Read Me.txt" })
    #expect(readMe.type == "TEXT" && readMe.creator == "ttxt" && readMe.fileSize == 7)
    let movie = try #require(files.first { $0.name == "Movie.mov" })
    #expect(movie.type == "HTft" && movie.creator == "HTLC" && movie.fileSize == 10)

    // A link inside is followed.
    #expect(try await guest.client.getFileList(path: ["Link"]).map(\.name) == ["One.jpg", "Two.png"])
  }

  @Test func infoHasEverythingTheClientNeeds() async throws {
    let shared = try SharedFolder()
    let file = try shared.file("Notes.txt", "Some notes", comment: "From the host")
    let modified = try #require(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
    try shared.file("Folder/Inside.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    let details = try #require(try await guest.client.getFileInfo(name: "Notes.txt", path: []))
    #expect(details.type == "TEXT" && details.creator == "ttxt")
    #expect(details.size == 10)
    #expect(details.comment == "From the host")
    // Dates go as their year and the seconds since it began, which the client reads in GMT.
    #expect(abs(details.modified.timeIntervalSince(modified)) < 1)
    let folder = try #require(try await guest.client.getFileInfo(name: "Folder", path: []))
    #expect(folder.type == "Folder" && folder.creator == "n/a")
  }

  @Test func namesTheClientCantSpellStillMatch() async throws {
    let shared = try SharedFolder()
    try shared.file("日本語/中.txt")
    try shared.file("Café/Menu.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    // The client sends path parts in Mac OS Roman, with "?" for what it can't spell.
    #expect(try await guest.client.getFileList(path: ["日本語"]).map(\.name) == ["中.txt"])
    #expect(try await guest.client.getFileList(path: ["Café"]).map(\.name) == ["Menu.txt"])
  }

  // MARK: - Staying Inside

  @Test func pathsCantLeaveTheSharedFolder() async throws {
    let shared = try SharedFolder()
    try shared.file("Inside/File.txt")
    try shared.file(".private/Secret.txt")
    try shared.link("Escape", to: "/private/etc")
    try shared.link("Up", to: "..")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    for path in [[".."], ["..", ".."], ["Inside", "..", ".."], ["Escape"], ["Up"], [".private"], ["/private/etc"], ["Inside/.."]] {
      await #expect(throws: (any Error).self, "\(path)") {
        _ = try await guest.client.getFileList(path: path)
      }
    }
    // Nor can anything outside, or hidden, be looked at.
    await #expect(throws: (any Error).self) {
      _ = try await guest.client.getFileInfo(name: "passwd", path: ["Escape"])
    }
    await #expect(throws: (any Error).self) {
      _ = try await guest.client.getFileInfo(name: "Secret.txt", path: [".private"])
    }
  }

  @Test func aLinkThatComesToLeadOutsideIsNoLongerFollowed() async throws {
    let shared = try SharedFolder()
    try shared.file("Pictures/One.jpg")
    try shared.link("In", to: "Pictures")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    #expect(try await guest.client.getFileList(path: ["In"]).map(\.name) == ["One.jpg"])

    // What it leads to becomes a link out.
    try FileManager.default.moveItem(at: shared.folder.appending(component: "Pictures"), to: shared.folder.appending(component: "Moved"))
    try shared.link("Pictures", to: "/private/etc")
    await #expect(throws: (any Error).self) {
      _ = try await guest.client.getFileList(path: ["In"])
    }
  }

  @Test func pipesAreNeverOpened() async throws {
    let shared = try SharedFolder()
    try shared.pipe("Pipe")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    // Opening one to read would wait for a writer that never comes.
    await #expect(throws: (any Error).self) {
      _ = try await guest.client.getFileInfo(name: "Pipe", path: [])
    }
    #expect(try await guest.client.getFileList().isEmpty)
  }

  // MARK: - Drop Boxes

  @Test func dropBoxesShowTheirContentsOnlyToThoseWhoCanSeeIn() async throws {
    let shared = try SharedFolder()
    try shared.file("Drop Box/Secret.txt")
    try shared.file("Drop Box/Inner/Deeper.txt")
    // An upload that hasn't finished, the guest's, as guests from this Mac are, and someone else's.
    let theirs = try shared.file("Drop Box/.Coming.txt.hotline-upload", "Half")
    _ = setxattr(theirs.path(percentEncoded: false), HotlineServerShare.uploaderName, "address 127.0.0.1", 17, 0, 0)
    let others = try shared.file("Drop Box/.Private.txt.hotline-upload", "Half")
    _ = setxattr(others.path(percentEncoded: false), HotlineServerShare.uploaderName, "address 10.0.0.9", 16, 0, 0)
    try shared.link("Peek", to: "Drop Box")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect(name: "Guest")
    defer { Task { await guest.disconnect() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }

    // Only an upload of theirs that hasn't finished, so they can pick it up again.
    #expect(try await guest.client.getFileList(path: ["Drop Box"]).map(\.name) == ["Coming.txt"])
    for (name, path) in [("Secret.txt", ["Drop Box"]), ("Deeper.txt", ["Drop Box", "Inner"]), ("Secret.txt", ["Peek"])] {
      await #expect(throws: (any Error).self) {
        _ = try await guest.client.getFileInfo(name: name, path: path)
      }
    }
    for path in [["Drop Box", "Inner"], ["Peek"]] {
      await #expect(throws: (any Error).self) {
        _ = try await guest.client.getFileList(path: path)
      }
    }
    // Someone who can see into drop boxes sees everything.
    #expect(try await admin.client.getFileList(path: ["Drop Box"]).map(\.name) == ["Coming.txt", "Inner", "Private.txt", "Secret.txt"])
  }

  // MARK: - Changing

  @Test func changesNeedTheAccountToAllowThem() async throws {
    let shared = try SharedFolder()
    try shared.file("Keep.txt")
    try shared.file("Folder/Inside.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }

    await Self.expect("You can't delete files on this server.") { try await guest.client.deleteFile(name: "Keep.txt", path: []) }
    await Self.expect("You can't delete folders on this server.") { try await guest.client.deleteFile(name: "Folder", path: []) }
    await Self.expect("You can't rename files on this server.") { try await guest.client.setFileInfo(name: "Keep.txt", path: [], newName: "New.txt") }
    await Self.expect("You can't set file comments on this server.") { try await guest.client.setFileInfo(name: "Keep.txt", path: [], comment: "Hi") }
    await Self.expect("You can't move files on this server.") { try await guest.client.moveFile(name: "Keep.txt", path: [], to: ["Folder"]) }
    await Self.expect("You can't make folders on this server.") { try await guest.client.newFolder(name: "New", path: []) }

    // Hotline's own client never asks to make an alias, so it's asked for by hand.
    let raw = try await RawClient.connect(to: local.port)
    _ = try await raw.handshake()
    _ = try await raw.logIn(version: 123)
    var alias = await raw.transaction(.makeFileAlias)
    alias.fields = [RawClient.field(.fileName, Array("Keep.txt".utf8)), RawClient.field(.filePath, [0, 0]), RawClient.field(.fileNewPath, [0, 0])]
    let reply = try await raw.request(alias)
    #expect(reply.errorCode == 1 && reply.getField(type: .errorText)?.getString() == "Aliases can't be made on this server.")
    await raw.close()
  }

  @Test func listingsShowEveryChangeAtOnce() async throws {
    let shared = try SharedFolder()
    try shared.file("Read Me.txt", "Hello")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    try await admin.client.newFolder(name: "Notes", path: [])
    let first = try await admin.client.getFileList()
    #expect(first.map(\.name) == ["Notes", "Read Me.txt"])
    #expect(try await admin.client.getFileList().map(\.name) == first.map(\.name))

    // Something put in from Finder changes the folder, so it's read again.
    try shared.file("Added.txt", "Hi")
    #expect(try await admin.client.getFileList().map(\.name) == ["Added.txt", "Notes", "Read Me.txt"])
    // A change the server makes inside a folder doesn't change the one around it, but it's read
    // again too, with what's in that folder now.
    #expect(try await admin.client.getFileList().first { $0.name == "Notes" }?.fileSize == 0)
    try await admin.client.newFolder(name: "Ideas", path: ["Notes"])
    #expect(try await admin.client.getFileList().first { $0.name == "Notes" }?.fileSize == 1)
  }

  @Test func whatsAllowedIsDoneInPlace() async throws {
    let shared = try SharedFolder()
    try shared.file("Read Me.txt", "Hello")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }

    try await admin.client.newFolder(name: "Notes/Ideas", path: [])
    try await admin.client.setFileInfo(name: "Read Me.txt", path: [], newName: "Hello.txt", comment: "First")
    try await admin.client.moveFile(name: "Hello.txt", path: [], to: ["Notes/Ideas"])
    // A "/" in a name is kept as ":" on disk, as Finder does, and shown as "/" again.
    let moved = shared.folder.appending(component: "Notes:Ideas").appending(component: "Hello.txt")
    #expect(FileManager.default.fileExists(atPath: moved.path(percentEncoded: false)))
    #expect(try await admin.client.getFileInfo(name: "Hello.txt", path: ["Notes/Ideas"])?.comment == "First")
    // Clearing a comment, as classic clients do, with nothing.
    try await admin.client.setFileInfo(name: "Hello.txt", path: ["Notes/Ideas"], comment: "")
    #expect(try await admin.client.getFileInfo(name: "Hello.txt", path: ["Notes/Ideas"])?.comment == "")

    // Deleting moves it to the Trash, never erasing it.
    try await admin.client.deleteFile(name: "Notes/Ideas", path: [])
    #expect(try await admin.client.getFileList().isEmpty)
    #expect(FileManager.default.fileExists(atPath: shared.trash.appending(component: "Notes:Ideas").appending(component: "Hello.txt").path(percentEncoded: false)))

    await local.server.writeActivity()
    let entries = try await local.database.activity(of: nil, limit: 100)
    #expect(Set(entries.map(\.kind)).isSuperset(of: [.folderMade, .fileRenamed, .fileMoved, .fileDeleted]))
    let renamed = try #require(entries.first { $0.kind == .fileRenamed })
    #expect(renamed.parts == ["Read Me.txt", "Hello.txt"])
  }

  @Test func changesThatWouldGoWrongAreRefused() async throws {
    let shared = try SharedFolder()
    try shared.file("One.txt")
    try shared.file("Two.txt")
    try shared.file("Folder/Inner/Deep.txt")
    try shared.file("Drop Box/Dropped.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }

    await Self.expect("Something with that name is already there.") { try await admin.client.setFileInfo(name: "One.txt", path: [], newName: "Two.txt") }
    await Self.expect("A folder can't be moved into itself.") { try await admin.client.moveFile(name: "Folder", path: [], to: ["Folder", "Inner"]) }
    for name in [".hidden", "..", "Colon:Name", "Line\rBreak"] {
      await Self.expect("That name can't be used.") { try await admin.client.newFolder(name: name, path: []) }
    }
    await Self.expect("That file or folder can't be found.") { try await admin.client.deleteFile(name: "Missing.txt", path: []) }
    #expect(FileManager.default.fileExists(atPath: shared.folder.appending(component: "Two.txt").path(percentEncoded: false)))
  }

  @Test func someoneWhoCantSeeIntoDropBoxesCantRenameThem() async throws {
    let shared = try SharedFolder()
    try shared.file("Drop Box/Dropped.txt")
    try shared.file("Folder/Inside.txt")
    let local = try await Self.serve(shared)
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    // An account that can rename, but not see into drop boxes.
    try await admin.client.createUser(name: "Renamer", login: "renamer", password: "pw", access: (HotlineUserAccessOptions.guest.union([.canRenameFolders])).rawValue)
    let renamer = try await local.connect(name: "Renamer", login: "renamer", password: "pw")
    defer { Task { await renamer.disconnect() } }

    await Self.expect("You can't see inside drop boxes.") { try await renamer.client.setFileInfo(name: "Drop Box", path: [], newName: "Open") }
    await Self.expect("You can't see inside drop boxes.") { try await renamer.client.setFileInfo(name: "Folder", path: [], newName: "Drop Box 2") }
    try await renamer.client.setFileInfo(name: "Folder", path: [], newName: "Renamed")
  }

  // MARK: - Not Sharing

  @Test func withNothingSharedListsAreEmptyAndTheRestSaysSo() async throws {
    let shared = try SharedFolder()
    try shared.file("Read Me.txt")
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    // A folder's handed over, but sharing's off.
    await local.server.share(try shared.share())
    let guest = try await local.connect()
    defer { Task { await guest.disconnect() } }
    #expect(try await guest.client.getFileList().isEmpty)
    await Self.expect("This server isn't sharing files.") { _ = try await guest.client.getFileInfo(name: "Read Me.txt", path: []) }
  }

  // MARK: -

  /// A server sharing `shared`.
  static func serve(_ shared: SharedFolder) async throws -> LocalServer {
    let local = try await LocalServer.start {
      $0.files.isOn = true
    }
    await local.server.share(try shared.share())
    return local
  }

  /// Expects `work` to fail with the server saying `message`.
  static func expect(_ message: String, _ work: @escaping () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) async {
    await #expect(sourceLocation: sourceLocation) {
      try await work()
    } throws: { error in
      guard case HotlineClientError.serverError(_, let said) = error else {
        return false
      }
      return said == message
    }
  }
}

/// A folder of files to share, with a Trash of its own, removed afterwards.
final class SharedFolder: Sendable {
  let folder: URL
  let trash: URL

  init() throws {
    let base = FileManager.default.temporaryDirectory.appending(component: "Hotline Shared \(UUID())")
    self.folder = base.appending(component: "Files")
    self.trash = base.appending(component: "Trash")
    try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: self.trash, withIntermediateDirectories: true)
  }

  deinit {
    try? FileManager.default.removeItem(at: self.folder.deletingLastPathComponent())
  }

  /// The share, with plenty of space free, and its own Trash.
  func share(freeSpace: Int64 = 100_000_000_000) throws -> HotlineServerShare {
    let trash = self.trash
    return try HotlineServerShare(folder: self.folder, freeSpace: { freeSpace }, trash: { url in
      try FileManager.default.moveItem(at: url, to: trash.appending(component: url.lastPathComponent))
    })
  }

  /// Makes a file at `path`, and the folders to it, with `text` in it, a Finder comment, and hidden
  /// by Finder, as asked.
  @discardableResult
  func file(_ path: String, _ text: String = "Hello", comment: String? = nil, invisible: Bool = false) throws -> URL {
    let url = self.folder.appending(path: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    if let comment {
      let data = try PropertyListSerialization.data(fromPropertyList: comment, format: .binary, options: 0)
      _ = data.withUnsafeBytes { setxattr(url.path(percentEncoded: false), "com.apple.metadata:kMDItemFinderComment", $0.baseAddress, data.count, 0, 0) }
    }
    if invisible {
      var info = [UInt8](repeating: 0, count: 32)
      info[8] = 0x40
      _ = setxattr(url.path(percentEncoded: false), "com.apple.FinderInfo", &info, 32, 0, 0)
    }
    return url
  }

  func pipe(_ path: String) throws {
    #expect(mkfifo(self.folder.appending(path: path).path(percentEncoded: false), 0o644) == 0)
  }

  func link(_ path: String, to target: String) throws {
    try FileManager.default.createSymbolicLink(atPath: self.folder.appending(path: path).path(percentEncoded: false), withDestinationPath: target)
  }
}
