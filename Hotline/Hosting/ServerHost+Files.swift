#if os(macOS)
import AppKit
import Foundation

/// The folder your server shares files from. It's chosen in Settings and kept by a bookmark in the
/// server's folder, as it's the server's, though not in a copy of it, as the files aren't. Hotline
/// opens it as it opens, and as the server starts, in case it's back after it couldn't be found,
/// and keeps it open until another's chosen, so the server can share it whenever it's on.
extension ServerHost {
  /// Where the bookmark to the shared folder's kept.
  var sharedFolderBookmarkURL: URL {
    self.folder.url.appending(component: "Shared Folder.bookmark")
  }

  /// Why files can't be shared while they're meant to be: no folder's chosen, or the one that was
  /// can't be found, as when it's on a disk that isn't connected, with the way to put it right.
  var filesProblem: HostProblem? {
    guard self.configuration.files.isOn, self.sharedFolder == nil else {
      return nil
    }
    if let refusal = self.sharedFolderRefusal {
      return HostProblem(refusal, fix: .sharedFolder)
    }
    if let name = self.sharedFolderName {
      return HostProblem("Hotline can't find “\(name)”, the folder your server shares files from.", fix: .sharedFolder)
    }
    return HostProblem("Choose a folder for your server to share files from.", fix: .sharedFolder)
  }

  /// How files are shared, in a few words, as the Files row says it.
  var filesSummary: String {
    let files = self.configuration.files
    guard files.isOn else {
      return "Off"
    }
    guard self.sharedFolder != nil, let name = self.sharedFolderName else {
      if self.sharedFolderRefusal != nil, let name = self.sharedFolderName {
        return "Can't share “\(name)”"
      }
      return self.sharedFolderName.map { "Can't find “\($0)”" } ?? "Choose a folder to share"
    }
    return "Sharing “\(name)”" + (files.allowsChanges ? ", uploads enabled" : "")
  }

  // MARK: - Choosing

  /// Why `url` can't be shared, or nil if it can. Not the whole disk, nor your home folder, which has
  /// everything of yours in it, or a folder with it inside, nor the server's own folder, or one with
  /// it inside, which has its accounts and key in it, nor anything in the Trash. Folders are told
  /// apart by what they are, not how their paths are written, as one folder can be reached by
  /// several, like "/Users" and "/System/Volumes/Data/Users".
  func refusal(toShare url: URL) -> String? {
    var isFolder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isFolder), isFolder.boolValue,
          let chosen = Self.identity(of: url) else {
      return "Choose a folder."
    }
    let above = Self.identities(upFrom: url)
    if [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/System/Volumes/Data")].compactMap(Self.identity).contains(chosen) {
      return "Your whole disk can't be shared. Choose a folder on it instead."
    }
    if let home = Self.homeFolder.map({ URL(fileURLWithPath: $0) }) {
      if Self.identity(of: home) == chosen {
        return "Your home folder can't be shared, as everything of yours is in it. Choose a folder in it instead."
      }
      if Self.identities(upFrom: home).contains(chosen) {
        return "That folder has your home folder in it. Choose a folder in your home folder instead."
      }
      if let trash = Self.identity(of: home.appending(component: ".Trash")), above.contains(trash) {
        return "That folder is in the Trash."
      }
    }
    if url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) {
      return "That folder is in the Trash."
    }
    if let server = Self.identity(of: self.folder.url), above.contains(server) || Self.identities(upFrom: self.folder.url).contains(chosen) {
      return "That folder has your server's own files in it. Choose another."
    }
    return nil
  }

  /// What a folder is, its disk and its number there, however its path is written.
  private struct Identity: Equatable {
    let device: Int32
    let inode: UInt64
  }

  private static func identity(of url: URL) -> Identity? {
    var info = stat()
    guard stat(url.path(percentEncoded: false), &info) == 0 else {
      return nil
    }
    return Identity(device: info.st_dev, inode: info.st_ino)
  }

  /// What each folder is, from `url` up to the top of its disk, `url` included.
  private static func identities(upFrom url: URL) -> [Identity] {
    var identities: [Identity] = []
    var current = url.standardizedFileURL
    for _ in 0..<256 {
      if let identity = Self.identity(of: current) {
        identities.append(identity)
      }
      let parent = current.deletingLastPathComponent()
      guard parent.path(percentEncoded: false) != current.path(percentEncoded: false) else {
        break
      }
      current = parent
    }
    return identities
  }

  /// Shares files from `url`, once it's been checked that it can be: keeps a bookmark to it, opens
  /// it, hands it to the server, and turns sharing on.
  func shareFolder(_ url: URL) async throws {
    if let refusal = self.refusal(toShare: url) {
      throw HostFilesFailure(refusal)
    }
    let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: [.nameKey], relativeTo: nil)
    try bookmark.write(to: self.sharedFolderBookmarkURL, options: .atomic)
    self.openSharedFolder()
    if let server = self.server {
      await self.handSharedFolder(to: server)
    }
    self.update { $0.files.isOn = true }
  }

  /// Opens the shared folder, as its bookmark has it, closing the one that was open. A bookmark to a
  /// folder that's been moved is renewed. One that can't be found leaves its name, to say so.
  func openSharedFolder() {
    self.sharedFolderAccess?.stopAccessingSecurityScopedResource()
    self.sharedFolderAccess = nil
    self.sharedFolder = nil
    self.sharedFolderRefusal = nil
    guard let bookmark = try? Data(contentsOf: self.sharedFolderBookmarkURL) else {
      self.sharedFolderName = nil
      return
    }
    self.sharedFolderName = URL.resourceValues(forKeys: [.nameKey], fromBookmarkData: bookmark)?.name
    var isStale = false
    guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &isStale) else {
      return
    }
    if url.startAccessingSecurityScopedResource() {
      self.sharedFolderAccess = url
    }
    var isFolder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isFolder), isFolder.boolValue else {
      return
    }
    self.sharedFolderName = url.lastPathComponent
    // Checked again wherever it is now, as it may have been moved somewhere it can't be shared
    // from, like the Trash.
    if let refusal = self.refusal(toShare: url) {
      self.sharedFolderRefusal = refusal
      return
    }
    self.sharedFolder = url
    if isStale, let renewed = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: [.nameKey], relativeTo: nil) {
      try? renewed.write(to: self.sharedFolderBookmarkURL, options: .atomic)
    }
  }

  /// Has the server share the folder that's open, or nothing, when none is. One it can't open is
  /// as good as missing.
  func handSharedFolder(to server: HotlineServer) async {
    do {
      try await server.share(folder: self.sharedFolder)
    } catch {
      self.sharedFolder = nil
    }
  }

  /// Your home folder, rather than Hotline's own, which it has for a home inside its container.
  static var homeFolder: String? {
    guard let user = getpwuid(getuid()), let home = user.pointee.pw_dir else {
      return nil
    }
    return String(cString: home)
  }

  /// Where something is, with your home folder as "~", as Finder says it.
  static func shownPath(of url: URL) -> String {
    var path = url.path(percentEncoded: false)
    if path.count > 1, path.hasSuffix("/") {
      path.removeLast()
    }
    if let home = self.homeFolder, path == home || path.hasPrefix(home + "/") {
      return "~" + path.dropFirst(home.count)
    }
    return path
  }

  // MARK: - Folders for Uploads

  /// A folder at the top of the shared folder that takes uploads, as its name says: one for them, or
  /// a drop box.
  struct UploadFolder: Identifiable, Equatable, Sendable {
    let name: String
    let isDropBox: Bool

    var id: String {
      self.name
    }
  }

  /// The folders at the top of the shared folder that take uploads, sorted as Finder sorts them.
  func uploadFolders() async -> [UploadFolder] {
    guard let folder = self.sharedFolder else {
      return []
    }
    return await Task.detached(priority: .utility) {
      let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
      return names.filter { name in
        var isFolder: ObjCBool = false
        return !name.hasPrefix(".") && HotlineServerShare.takesUploads(name)
          && FileManager.default.fileExists(atPath: folder.appending(component: name).path(percentEncoded: false), isDirectory: &isFolder) && isFolder.boolValue
      }
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
      .map { UploadFolder(name: $0.replacingOccurrences(of: ":", with: "/"), isDropBox: HotlineServerShare.isDropBox($0)) }
    }.value
  }

  /// Makes a folder at the top of the shared folder for uploads, "Uploads", or a drop box, "Drop
  /// Box", numbered when there's one by that name already.
  func makeUploadFolder(dropBox: Bool) throws {
    guard let folder = self.sharedFolder else {
      throw HostFilesFailure("Choose a folder to share first.")
    }
    let base = dropBox ? "Drop Box" : "Uploads"
    for number in 1...1_000 {
      let url = folder.appending(component: number == 1 ? base : "\(base) \(number)", directoryHint: .isDirectory)
      do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return
      } catch let error as CocoaError where error.code == .fileWriteFileExists {
        continue
      }
    }
  }

  // MARK: - Transfers

  /// Looks at what's being downloaded and uploaded now.
  func refreshTransfers() async {
    guard self.isRunning, let server = self.server else {
      self.transfers = []
      return
    }
    let transfers = await server.transfers()
    if transfers != self.transfers {
      self.transfers = transfers
    }
  }

  /// Ends a download or upload. An upload's kept to be picked up again.
  func cancel(_ transfer: HotlineServerTransfer) async {
    await self.server?.cancelTransfer(transfer.id)
    await self.refreshTransfers()
  }
}

/// Why a folder couldn't be shared, as it's said.
struct HostFilesFailure: LocalizedError {
  let message: String

  init(_ message: String) {
    self.message = message
  }

  var errorDescription: String? {
    self.message
  }
}
#endif
