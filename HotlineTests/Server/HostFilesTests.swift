import Foundation
import NetSocket
import Testing
@testable import Hotline

/// Sharing files as the app has it: choosing the folder, keeping it, finding it again, saying when
/// it can't be found, the folders for uploads, and what's being transferred.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct HostFilesTests {
  @Test func foldersThatShouldntBeSharedAreTurnedDown() async throws {
    try await self.withHost { host in
      let shared = try SharedFolder()
      #expect(host.refusal(toShare: shared.folder) == nil)
      #expect(host.refusal(toShare: URL(fileURLWithPath: "/"))?.contains("whole disk") == true)
      let home = try #require(ServerHost.homeFolder)
      #expect(host.refusal(toShare: URL(fileURLWithPath: home))?.contains("home folder") == true)
      // The server's own folder, one inside it, and one it's inside.
      try FileManager.default.createDirectory(at: host.folder.url.appending(component: "Inside"), withIntermediateDirectories: true)
      for folder in [host.folder.url, host.folder.url.appending(component: "Inside"), host.folder.url.deletingLastPathComponent()] {
        #expect(host.refusal(toShare: folder)?.contains("server's own files") == true)
      }
      let file = try shared.file("Read Me.txt")
      #expect(host.refusal(toShare: file) == "Choose a folder.")
      // However their paths are written, as the same folders can be reached through the disk's
      // own path to them.
      #expect(host.refusal(toShare: URL(fileURLWithPath: "/System/Volumes/Data"))?.contains("whole disk") == true)
      #expect(host.refusal(toShare: URL(fileURLWithPath: "/System/Volumes/Data" + home))?.contains("home folder") == true)
      #expect(host.refusal(toShare: URL(fileURLWithPath: "/System/Volumes/Data/Users"))?.contains("home folder") == true)
      // Nothing in a Trash.
      let trashed = shared.folder.appending(path: ".Trashes/Old")
      try FileManager.default.createDirectory(at: trashed, withIntermediateDirectories: true)
      #expect(host.refusal(toShare: trashed) == "That folder is in the Trash.")
      await #expect(throws: HostFilesFailure.self) {
        try await host.shareFolder(URL(fileURLWithPath: "/"))
      }
      #expect(host.configuration.files.isOn == false)
    }
  }

  @Test func theChosenFolderIsKeptAndFoundAgain() async throws {
    try await self.withHost { host in
      let shared = try SharedFolder()
      #expect(host.filesSummary == "Off")
      try await host.shareFolder(shared.folder)
      #expect(host.configuration.files.isOn)
      #expect(host.sharedFolder?.standardizedFileURL == shared.folder.standardizedFileURL)
      #expect(host.filesSummary == "Sharing “Files”")
      #expect(host.filesProblem == nil)
      #expect(FileManager.default.fileExists(atPath: host.sharedFolderBookmarkURL.path(percentEncoded: false)))

      // As Hotline opens again.
      let again = ServerHost(folder: host.folder, keychainLabel: "unused", affectsThisMac: false)
      // Opened off the main thread, and not a problem meanwhile.
      #expect(again.filesProblem == nil)
      #expect(await eventually { @MainActor in again.sharedFolder.map { _ in true } } == true)
      #expect(again.sharedFolder?.standardizedFileURL == shared.folder.standardizedFileURL)
      #expect(again.configuration.files.isOn)
      again.update { $0.files.allowsChanges = true }
      #expect(again.filesSummary == "Sharing “Files”, uploads enabled")
    }
  }

  @Test func aFolderThatCantBeFoundIsAProblemToPutRight() async throws {
    try await self.withHost { host in
      // Sharing on, with no folder chosen, as a server brought from another Mac has it.
      host.update { $0.files.isOn = true }
      #expect(host.filesProblem?.fix == .sharedFolder)
      #expect(host.filesSummary == "Choose a folder to share")

      let shared = try SharedFolder()
      let moved = shared.folder.deletingLastPathComponent().appending(component: "Gone")
      try await host.shareFolder(shared.folder)
      #expect(host.filesProblem == nil)
      // Gone altogether, as on a disk that's been disconnected.
      try FileManager.default.moveItem(at: shared.folder, to: moved)
      try FileManager.default.removeItem(at: moved)
      await host.openSharedFolder()
      #expect(host.sharedFolder == nil)
      #expect(host.sharedFolderName == "Files")
      #expect(host.filesSummary == "Can't find “Files”")
      #expect(host.filesProblem?.text.contains("can't find “Files”") == true)
      #expect(host.filesProblem?.fix == .sharedFolder)
      // And off, it isn't one.
      host.update { $0.files.isOn = false }
      #expect(host.filesProblem == nil)
    }
  }

  @Test func aFolderThatsMovedIsFollowed() async throws {
    try await self.withHost { host in
      let shared = try SharedFolder()
      try shared.file("Read Me.txt")
      try await host.shareFolder(shared.folder)
      let moved = shared.folder.deletingLastPathComponent().appending(component: "Moved Files")
      try FileManager.default.moveItem(at: shared.folder, to: moved)
      await host.openSharedFolder()
      #expect(host.sharedFolder?.standardizedFileURL.resolvingSymlinksInPath() == moved.standardizedFileURL.resolvingSymlinksInPath())
      #expect(host.sharedFolderName == "Moved Files")
    }
  }

  @Test func foldersForUploadsAreListedAsTheyAreNow() async throws {
    try await self.withHost { host in
      let shared = try SharedFolder()
      for name in ["Uploads", "Photos", "Drop Box", ".Hidden Uploads"] {
        try FileManager.default.createDirectory(at: shared.folder.appending(component: name), withIntermediateDirectories: true)
      }
      try shared.file("Upload Notes.txt")
      try await host.shareFolder(shared.folder)
      #expect(await host.uploadFolders() == [.init(name: "Drop Box", isDropBox: true), .init(name: "Uploads", isDropBox: false)])

      // Made in Finder, they're there the next time they're looked at.
      for name in ["Uploads 2", "Drop Box 2"] {
        try FileManager.default.createDirectory(at: shared.folder.appending(component: name), withIntermediateDirectories: true)
      }
      #expect(await host.uploadFolders().map(\.name) == ["Drop Box", "Drop Box 2", "Uploads", "Uploads 2"])
    }
  }

  @Test func aRunningServerSharesWhatsChosenAndShowsWhatsGoing() async throws {
    try await self.withHost { host in
      let shared = try SharedFolder()
      try shared.file("Read Me.txt", "Hello")
      try shared.file("Big.bin", data: ServerTransfersTests.bytes(2_000_000))
      host.update {
        $0.files.isOn = true
        $0.files.downloads.bytesPerSecondPerPerson = 100_000
      }
      await host.start()
      // Chosen while it's on, which it shares from then.
      try await host.shareFolder(shared.folder)

      let client = try await HotlineClient.connect(
        host: "127.0.0.1", port: host.configuration.port, connectTimeout: 5,
        login: HotlineLogin(login: "", password: "", username: "Visitor", iconID: 128)
      )
      defer { Task { await client.disconnect() } }
      #expect(try await client.getFileList().map(\.name) == ["Big.bin", "Read Me.txt"])

      // A download, held back by the speed limit, shows while it's going, and can be stopped.
      let offered = try #require(try await client.downloadFile(name: "Big.bin", path: []))
      let socket = try await NetSocket.connect(host: "127.0.0.1", port: host.configuration.port + 1)
      var header = Data("HTXF".utf8)
      header.append(offered.referenceNumber, endian: .big)
      header.append(UInt32(0), endian: .big)
      header.append(UInt32(0), endian: .big)
      try await socket.write(header)
      let going = await eventually { @MainActor in
        await host.refreshTransfers()
        return host.transfers.first
      }
      #expect(going?.path == "Big.bin")
      #expect(going?.direction == .download)
      #expect(going?.personName == "Visitor")
      #expect(await host.liveStatistics()?.transfers == 1)
      if let going {
        await host.cancel(going)
      }
      #expect(await eventually { @MainActor in
        await host.refreshTransfers()
        return host.transfers.isEmpty ? true : nil
      } == true)
      await socket.close()
    }
  }

  @Test func aCopyOfTheServerLeavesItsFolderOut() async throws {
    try await self.withHost { host in
      let shared = try SharedFolder()
      try await host.shareFolder(shared.folder)
      let copy = FileManager.default.temporaryDirectory.appending(component: "Hotline Files Export \(UUID()).hotlineserver")
      defer { try? FileManager.default.removeItem(at: copy) }
      try await host.export(to: copy, password: "secret")

      try await self.withHost { other in
        try await other.importServer(from: copy, password: "secret")
        // Sharing's as it was, but the folder has to be chosen again on this Mac.
        #expect(other.configuration.files.isOn)
        #expect(other.sharedFolderName == nil)
        #expect(other.filesProblem?.fix == .sharedFolder)
      }
    }
  }

  // MARK: -

  /// A host with a folder and a keychain label of its own, on a free port on this Mac only, gone
  /// afterwards.
  private func withHost(_ body: (ServerHost) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Hotline Server Files Test \(UUID())")
    let label = "Hotline Server Files Test \(UUID())"
    let host = ServerHost(folder: HotlineServerFolder(url: folder), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    // Opened as Hotline opens, off the main thread, before anything's looked at.
    await host.sharedFolderOpening?.value
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: folder)
    }
    do {
      try await body(host)
    } catch {
      await host.closeForTesting()
      throw error
    }
    await host.closeForTesting()
  }
}
