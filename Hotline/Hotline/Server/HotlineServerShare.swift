#if os(macOS)
import Darwin
import Foundation

/// The folder a server shares, and everything done in it, kept inside it.
///
/// Nothing a client sends goes to the disk as it's typed. Each part of a path is matched against
/// what's really in the folder it's in, and only what's there is opened, a level at a time from the
/// shared folder down, with `openat` and `O_NOFOLLOW`. So no path climbs out of it, and nothing
/// swapped in partway sends one elsewhere. A symlink inside is followed only to somewhere inside,
/// by walking to where it leads the same way. Pipes, devices and other special files are never
/// opened, and nothing hidden is shown or reached.
///
/// Everything here blocks, so the server calls it through `HotlineServerWork.run`, off its actor.
public final class HotlineServerShare: Sendable {
  /// The shared folder, open for as long as it's shared, so it keeps working when it's moved.
  let root: Int32
  /// How much space is free on its disk, in bytes, which tests are told instead.
  let freeSpace: @Sendable () -> Int64?
  /// Moves something to the Trash, which tests do somewhere of their own.
  let moveToTrash: @Sendable (URL) throws -> Void

  /// The most items a listing holds, so its reply stays a size clients take.
  static let maxListed = 10_000
  /// The most names read from a folder, however many it has.
  static let maxRead = 100_000
  /// The most symlinks followed to get somewhere, so links to links can't go round for good.
  static let maxLinks = 8

  /// Opens `folder` to share, or throws `notFound` for one that can't be opened.
  public convenience init(folder: URL) throws {
    try self.init(folder: folder, freeSpace: nil, trash: nil)
  }

  /// The same, with how much free space there is told, and the Trash somewhere else, as tests
  /// have them.
  init(folder: URL, freeSpace: (@Sendable () -> Int64?)?, trash: (@Sendable (URL) throws -> Void)?) throws {
    let fd = Darwin.open(folder.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else {
      throw HotlineServerShareFailure.notFound
    }
    self.root = fd
    self.freeSpace = freeSpace ?? { Self.freeSpace(on: fd) }
    self.moveToTrash = trash ?? { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
  }

  deinit {
    close(self.root)
  }

  /// Where the shared folder is now, as it may have been moved since it was chosen.
  public var location: URL? {
    Self.path(of: self.root).map { URL(fileURLWithPath: $0, isDirectory: true) }
  }

  // MARK: - Paths

  /// A path as a client sends it: the names of the folders from the shared one down, as bytes.
  public struct Path: Sendable, Equatable {
    public var components: [[UInt8]]

    /// The most folders deep a path goes.
    static let maxDepth = 32

    public init(_ components: [[UInt8]] = []) {
      self.components = components
    }

    /// Read from a field, or nil for one that isn't a path. No field, or one too short to hold a
    /// name, is the shared folder itself, as classic servers have it. A path is a count, then for
    /// each name two reserved bytes, its length, and the name.
    init?(field: HotlineTransactionField?) {
      guard let data = field?.data, data.count >= 6 else {
        self.init()
        return
      }
      let count = Int(data[0]) << 8 | Int(data[1])
      guard count <= Self.maxDepth else {
        return nil
      }
      var components: [[UInt8]] = []
      var offset = 2
      for _ in 0..<count {
        guard offset + 3 <= data.count else {
          return nil
        }
        let length = Int(data[offset + 2])
        offset += 3
        guard length > 0, offset + length <= data.count else {
          return nil
        }
        components.append(Array(data[offset..<(offset + length)]))
        offset += length
      }
      self.init(components)
    }
  }

  /// Who's asking: what their account lets them do, whether the server lets anyone change its
  /// files, and how they write names.
  public struct Asker: Sendable {
    public var access: HotlineUserAccessOptions
    public var changesAllowed: Bool
    public var encoding: HotlineTextEncoding
    /// Whether how they write is sure, rather than guessed from their client.
    public var isSure: Bool

    public init(access: HotlineUserAccessOptions, changesAllowed: Bool, encoding: HotlineTextEncoding = .utf8, isSure: Bool = false) {
      self.access = access
      self.changesAllowed = changesAllowed
      self.encoding = encoding
      self.isSure = isSure
    }

    var seesDropBoxes: Bool {
      self.access.contains(.canViewDropBoxes)
    }
  }

  // MARK: - Items

  /// Something in a folder, as clients are told about it.
  public struct Item: Sendable, Equatable {
    /// Its name as shown, with any ":" it has on disk shown as "/", as Finder does.
    public var name: String
    public var isFolder: Bool
    /// Its type and creator codes, four bytes each.
    public var type: UInt32
    public var creator: UInt32
    /// Its data and resource forks' sizes, for a file.
    public var dataSize: UInt64
    public var resourceSize: UInt64
    /// How many things are in it, for a folder.
    public var itemCount: UInt32
    public var created: Date
    public var modified: Date
    /// Whether it's an upload that hasn't finished, which clients resume.
    public var isPartial: Bool

    /// The size clients are told: a file's forks together, or how many things a folder has.
    var listedSize: UInt32 {
      self.isFolder ? self.itemCount : UInt32(clamping: self.dataSize + self.resourceSize)
    }

    /// As a listing has it: type, creator, size, four reserved bytes, the name's script, and the
    /// name, in `encoding`.
    func record(for encoding: HotlineTextEncoding) -> Data {
      var data: [UInt8] = []
      data.append(self.type, endian: .big)
      data.append(self.creator, endian: .big)
      data.append(self.listedSize, endian: .big)
      data.append(UInt32(0), endian: .big)
      data.append(UInt16(0), endian: .big)
      let name = encoding.bytes(self.name, limit: 255)
      data.append(UInt16(name.count), endian: .big)
      data.append(contentsOf: name)
      return Data(data)
    }
  }

  /// The most a file can be and still be sent, as everything about it, headers and all, has to
  /// fit in four bytes.
  static let largestFile: UInt64 = UInt64(UInt32.max) - 256 * 1024

  // MARK: - Looking

  /// What's in the folder at `path`, sorted as Finder sorts, with uploads that haven't finished
  /// under the names they'll have. Inside a drop box, someone who can't see into drop boxes sees
  /// only the uploads that haven't finished, so theirs can be picked up again.
  public func list(_ path: Path, as asker: Asker) throws -> [Item] {
    let place = try self.place(path, as: asker)
    if place.isInsideDropBox, !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
    }
    let onlyPartial = place.isDropBox && !asker.seesDropBoxes
    var items: [Item] = []
    var partial: [Item] = []
    let staleBefore = Date.now.addingTimeInterval(-Self.partialKeptFor)
    for name in self.names(in: place.folder.fd) {
      if let final = Self.uploadName(ofPartial: name) {
        if let opened = self.open(name, in: place.folder.fd), opened.kind == .file,
           var item = self.item(opened.file, kind: .file, named: final) {
          // One no one's picked up in a week isn't going to be.
          if item.modified < staleBefore {
            unlinkat(place.folder.fd, name, 0)
            continue
          }
          item.isPartial = true
          item.type = HotlineServerFileTypes.code("HTft")
          item.creator = HotlineServerFileTypes.code("HTLC")
          item.resourceSize = 0
          partial.append(item)
        }
        continue
      }
      guard !onlyPartial, Self.isShown(name),
            let opened = self.open(name, in: place.folder.fd),
            !(opened.viaDropBox && !asker.seesDropBoxes),
            var item = self.item(opened.file, kind: opened.kind, named: name) else {
        continue
      }
      Self.hideCount(of: &item, named: name, from: asker)
      items.append(item)
    }
    // An upload that hasn't finished is listed only while nothing else has its name.
    let names = Set(items.map(\.name))
    items += partial.filter { !names.contains($0.name) }
    items.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    return Array(items.prefix(Self.maxListed))
  }

  /// What's known about `name` in the folder at `path`, and its Finder comment.
  public func info(of name: [UInt8], in path: Path, as asker: Asker) throws -> (item: Item, comment: String) {
    let found = try self.find(name, in: path, as: asker, partialToo: true)
    var item = found.item
    Self.hideCount(of: &item, named: found.diskName, from: asker)
    return (item, Self.comment(of: found.file.fd))
  }

  /// A drop box shows as empty to someone who can't see into it, as how much is in it is part of
  /// what's in it.
  static func hideCount(of item: inout Item, named name: String, from asker: Asker) {
    if item.isFolder, !asker.seesDropBoxes, Self.isDropBox(name) {
      item.itemCount = 0
    }
  }

  // MARK: - Changing

  /// What a change did, for the server's activity.
  public struct Changed: Sendable {
    public var isFolder: Bool
    /// Where it was, and where it is now, from the shared folder, as names are shown.
    public var from: String
    public var to: String
  }

  /// Renames `name` in the folder at `path` to `newName`, sets its Finder comment to `comment`,
  /// or both, checking that each is allowed before doing either. An empty comment clears it.
  public func change(_ name: [UInt8], in path: Path, newName: String?, comment: String?, as asker: Asker) throws -> Changed {
    let found = try self.find(name, in: path, as: asker, partialToo: false)
    let isFolder = found.item.isFolder
    guard asker.changesAllowed else {
      throw HotlineServerShareFailure.changesOff
    }
    let renaming = newName.flatMap { $0 == found.item.name ? nil : $0 }
    if renaming != nil {
      guard asker.access.contains(isFolder ? .canRenameFolders : .canRenameFiles) else {
        throw HotlineServerShareFailure.notAllowed(isFolder ? .renameFolders : .renameFiles)
      }
      // A drop box named to be one, or not to be, changes who can see into it.
      if !asker.seesDropBoxes, isFolder, Self.isDropBox(found.diskName) || Self.isDropBox(renaming ?? "") {
        throw HotlineServerShareFailure.dropBox
      }
    }
    if comment != nil {
      guard asker.access.contains(isFolder ? .canSetFolderComment : .canSetFileComment) else {
        throw HotlineServerShareFailure.notAllowed(isFolder ? .commentFolders : .commentFiles)
      }
    }
    var changed = Changed(isFolder: isFolder, from: found.shownPath, to: found.shownPath)
    if let renaming {
      guard let diskName = Self.diskName(for: renaming) else {
        throw HotlineServerShareFailure.badName
      }
      guard renameatx_np(found.folder.fd, found.diskName, found.folder.fd, diskName, UInt32(RENAME_EXCL)) == 0 else {
        throw Self.failure(errno)
      }
      changed.to = Self.shownPath(found.folderNames + [diskName])
    }
    if let comment {
      Self.setComment(comment, on: found.file.fd)
    }
    return changed
  }

  /// Moves `name` from the folder at `path` to the Trash, as classic servers did, so nothing's
  /// ever erased by someone connected.
  public func trash(_ name: [UInt8], in path: Path, as asker: Asker) throws -> Changed {
    let found = try self.find(name, in: path, as: asker, partialToo: true)
    let isFolder = found.item.isFolder
    guard asker.changesAllowed else {
      throw HotlineServerShareFailure.changesOff
    }
    guard asker.access.contains(isFolder ? .canDeleteFolders : .canDeleteFiles) else {
      throw HotlineServerShareFailure.notAllowed(isFolder ? .deleteFolders : .deleteFiles)
    }
    guard let folder = Self.path(of: found.folder.fd) else {
      throw HotlineServerShareFailure.notFound
    }
    do {
      try self.moveToTrash(URL(fileURLWithPath: folder).appending(component: found.diskName))
    } catch {
      throw HotlineServerShareFailure.couldNot(error.localizedDescription)
    }
    return Changed(isFolder: isFolder, from: found.shownPath, to: found.shownPath)
  }

  /// Makes a folder named `name` in the folder at `path`.
  public func makeFolder(named name: String, in path: Path, as asker: Asker) throws -> Changed {
    let place = try self.place(path, as: asker)
    if place.isDropBox || place.isInsideDropBox, !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
    }
    guard asker.changesAllowed else {
      throw HotlineServerShareFailure.changesOff
    }
    guard asker.access.contains(.canCreateFolders) else {
      throw HotlineServerShareFailure.notAllowed(.makeFolders)
    }
    guard let diskName = Self.diskName(for: name) else {
      throw HotlineServerShareFailure.badName
    }
    guard mkdirat(place.folder.fd, diskName, 0o755) == 0 else {
      throw Self.failure(errno)
    }
    let shown = Self.shownPath(place.names + [diskName])
    return Changed(isFolder: true, from: shown, to: shown)
  }

  /// Moves `name` from the folder at `path` into the folder at `destination`, keeping its name,
  /// and never over something already there.
  public func move(_ name: [UInt8], in path: Path, to destination: Path, as asker: Asker) throws -> Changed {
    let found = try self.find(name, in: path, as: asker, partialToo: false)
    let target = try self.place(destination, as: asker)
    if target.isDropBox || target.isInsideDropBox, !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
    }
    let isFolder = found.item.isFolder
    guard asker.changesAllowed else {
      throw HotlineServerShareFailure.changesOff
    }
    guard asker.access.contains(isFolder ? .canMoveFolders : .canMoveFiles) else {
      throw HotlineServerShareFailure.notAllowed(isFolder ? .moveFolders : .moveFiles)
    }
    // Not into itself, or anywhere inside it.
    if isFolder, let item = Self.path(of: found.file.fd), let into = Self.path(of: target.folder.fd),
       into == item || into.hasPrefix(item + "/") {
      throw HotlineServerShareFailure.intoItself
    }
    guard renameatx_np(found.folder.fd, found.diskName, target.folder.fd, found.diskName, UInt32(RENAME_EXCL)) == 0 else {
      throw Self.failure(errno)
    }
    return Changed(isFolder: isFolder, from: found.shownPath, to: Self.shownPath(target.names + [found.diskName]))
  }

  // MARK: - Transfers

  /// A file to send, open, with what's sent about it.
  struct Outgoing: Sendable {
    let file: Open
    let item: Item
    let comment: String
    /// Where it is, from the shared folder, as names are shown.
    let shownPath: String
  }

  /// `name` in the folder at `path`, open to send, for someone whose account lets them download.
  /// Only a whole file is sent, never a folder, or an upload that hasn't finished.
  func outgoing(_ name: [UInt8], in path: Path, as asker: Asker) throws -> Outgoing {
    guard asker.access.contains(.canDownloadFiles) else {
      throw HotlineServerShareFailure.notAllowed(.downloadFiles)
    }
    let found = try self.find(name, in: path, as: asker, partialToo: false)
    guard !found.item.isFolder else {
      throw HotlineServerShareFailure.notFound
    }
    return Outgoing(file: found.file, item: found.item, comment: Self.comment(of: found.file.fd), shownPath: found.shownPath)
  }

  /// Where an upload goes, and how much of it's there already, for one picked up again.
  struct Incoming: Sendable {
    let folder: Open
    let diskName: String
    let shownPath: String
    /// What tells where it goes apart from anywhere else, so two uploads never go to one place.
    let key: String
    let resume: HotlineFileResumeData?
  }

  /// Where an upload of `name` into the folder at `path` goes, if it's allowed there: changes
  /// allowed, an account that can upload, and, unless it can upload anywhere, a folder for
  /// uploads, as classic servers have it, which the shared folder itself never is. Into a drop
  /// box is fine, but not anywhere inside one, for someone who can't see into them. Nothing's
  /// ever replaced. One picked up again, `resuming`, has to have some of it there already.
  func incoming(named name: String, in path: Path, resuming: Bool, folder: Bool = false, merging: Bool = false, as asker: Asker) throws -> Incoming {
    let place = try self.place(path, as: asker)
    if place.isInsideDropBox, !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
    }
    guard asker.changesAllowed else {
      throw HotlineServerShareFailure.changesOff
    }
    guard asker.access.contains(folder ? .canUploadFolders : .canUploadFiles) else {
      throw HotlineServerShareFailure.notAllowed(folder ? .uploadFolders : .uploadFiles)
    }
    if !asker.access.contains(.canUploadAnywhere), !(place.names.last.map(Self.takesUploads) ?? false) {
      throw HotlineServerShareFailure.notForUploads
    }
    guard let diskName = Self.diskName(for: name) else {
      throw HotlineServerShareFailure.badName
    }
    var info = stat()
    if fstatat(place.folder.fd, diskName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
      // Only a folder's added to, and only when that's asked, as classic servers have it.
      guard folder, merging, info.st_mode & S_IFMT == S_IFDIR else {
        throw HotlineServerShareFailure.exists
      }
      // Adding to one would tell what's in it, which a drop box doesn't, to someone who can't see in.
      if !asker.seesDropBoxes, place.isDropBox || Self.isDropBox(diskName) {
        throw HotlineServerShareFailure.dropBox
      }
    }
    guard let folderPath = Self.path(of: place.folder.fd) else {
      throw HotlineServerShareFailure.notFound
    }
    var resume: HotlineFileResumeData?
    if resuming {
      guard let partial = Self.openPartial(Self.partialName(for: diskName), in: place.folder.fd, writing: false) else {
        throw HotlineServerShareFailure.notFound
      }
      let sizes = HotlineServerFlattened.sizes(of: partial.fd)
      resume = HotlineFileResumeData(dataOffset: UInt32(clamping: sizes.data), resourceOffset: UInt32(clamping: sizes.resource))
    }
    return Incoming(
      folder: place.folder, diskName: diskName, shownPath: Self.shownPath(place.names + [diskName]),
      key: folderPath + "/" + diskName, resume: resume
    )
  }

  /// The file an upload's written to, hidden beside where it goes until it's all in, open, with
  /// where each of its forks picks up.
  struct Receiving: Sendable {
    let folder: Open
    let file: Open
    let partialName: String
    let diskName: String
    let shownPath: String
    let dataOffset: UInt64
    let resourceOffset: UInt64
  }

  /// Opens the file an upload's written to, once it's checked again that the upload's allowed.
  /// A new one starts from nothing, letting go of any upload of the same file that didn't finish.
  /// One picked up again, from `resume`, has to have just what it was said to.
  func receiving(named name: String, in path: Path, resume: HotlineFileResumeData?, as asker: Asker) throws -> Receiving {
    let incoming = try self.incoming(named: name, in: path, resuming: resume != nil, as: asker)
    if resume == nil {
      let partialName = Self.partialName(for: incoming.diskName)
      if Self.openPartial(partialName, in: incoming.folder.fd, writing: false) != nil {
        unlinkat(incoming.folder.fd, partialName, 0)
      }
    }
    return try Self.receiving(incoming.diskName, in: incoming.folder, shownPath: incoming.shownPath, resume: resume)
  }

  /// Opens the file an upload of `diskName` into `folder` is written to: a new one, or, to pick one
  /// up again, the one there, if it has just what `resume` says.
  static func receiving(_ diskName: String, in folder: Open, shownPath: String, resume: HotlineFileResumeData?) throws -> Receiving {
    let partialName = Self.partialName(for: diskName)
    let file: Open
    if let resume {
      guard let partial = Self.openPartial(partialName, in: folder.fd, writing: true) else {
        throw HotlineServerShareFailure.notFound
      }
      let sizes = HotlineServerFlattened.sizes(of: partial.fd)
      guard sizes.data == UInt64(resume.dataOffset), sizes.resource == UInt64(resume.resourceOffset) else {
        throw HotlineServerShareFailure.notFound
      }
      file = partial
    } else {
      guard let created = Open(openat(folder.fd, partialName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)) else {
        throw Self.failure(errno)
      }
      file = created
    }
    return Receiving(
      folder: folder, file: file, partialName: partialName, diskName: diskName, shownPath: shownPath,
      dataOffset: UInt64(resume?.dataOffset ?? 0), resourceOffset: UInt64(resume?.resourceOffset ?? 0)
    )
  }

  /// Puts an upload that's all in where it goes, with what its info fork says about it, unless
  /// something's taken its name meanwhile, which is never replaced.
  func finish(_ receiving: Receiving, info: HotlineFileInfoFork?) throws {
    HotlineServerFlattened.finish(receiving.file.fd, info: info)
    guard renameatx_np(receiving.folder.fd, receiving.partialName, receiving.folder.fd, receiving.diskName, UInt32(RENAME_EXCL)) == 0 else {
      throw Self.failure(errno)
    }
  }

  /// Whether `bytes` more leaves room on the shared folder's disk: at least `minimumFree`, so
  /// people uploading never fill this Mac's disk. A disk that can't say has room.
  func hasRoom(for bytes: Int64) -> Bool {
    guard let free = self.freeSpace() else {
      return true
    }
    return free - max(0, bytes) >= Self.minimumFree
  }

  /// The space uploads always leave free.
  static let minimumFree: Int64 = 1024 * 1024 * 1024
  /// How long an upload that didn't finish is kept to be picked up again.
  static let partialKeptFor: TimeInterval = 7 * 86_400

  // MARK: - Folder Transfers

  /// The most a folder transfer can have in it, so neither end takes on more than it can.
  static let maxFolderItems = 10_000

  /// Something in a folder being downloaded: its names on disk, from that folder down.
  struct FolderItem: Sendable {
    let names: [String]
    let isFolder: Bool
  }

  /// A folder to download, and everything in it, as it's sent: each folder before what's in it.
  struct OutgoingFolder: Sendable {
    let shownPath: String
    let items: [FolderItem]
    /// All that's sent, if every file's sent whole.
    let size: UInt64
  }

  /// The folder `name` in the folder at `path`, and what's in it, for someone whose account lets
  /// them download folders. Throws `tooBig` for one with more in it than a transfer can have.
  func outgoingFolder(_ name: [UInt8], in path: Path, as asker: Asker) throws -> OutgoingFolder {
    let folder = try self.outgoingFolderItself(name, in: path, as: asker)
    var items: [FolderItem] = []
    var size: UInt64 = 0
    try self.walk(folder.file, from: [], as: asker, into: &items, size: &size)
    return OutgoingFolder(shownPath: folder.shownPath, items: items, size: size)
  }

  /// The folder a folder download's from, open, and where it is, once it's checked it can be.
  func outgoingFolderItself(_ name: [UInt8], in path: Path, as asker: Asker) throws -> (file: Open, shownPath: String) {
    guard asker.access.contains(.canDownloadFolders) else {
      throw HotlineServerShareFailure.notAllowed(.downloadFolders)
    }
    let found = try self.find(name, in: path, as: asker, partialToo: false)
    guard found.item.isFolder else {
      throw HotlineServerShareFailure.notFound
    }
    // A drop box itself would be all of what's in it.
    if Self.isDropBox(found.diskName), !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
    }
    return (found.file, found.shownPath)
  }

  /// What's in `folder`, and in each folder in it, sorted as Finder sorts, as it's listed. Links to
  /// folders aren't followed, so nothing's sent twice, or forever, and drop boxes aren't gone into
  /// by someone who can't see into them.
  private func walk(_ folder: Open, from names: [String], as asker: Asker, into items: inout [FolderItem], size: inout UInt64) throws {
    let entries = self.names(in: folder.fd).filter(Self.isShown).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    for name in entries {
      var info = stat()
      guard fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, let opened = self.open(name, in: folder.fd),
            !(opened.viaDropBox && !asker.seesDropBoxes),
            let item = self.item(opened.file, kind: opened.kind, named: name) else {
        continue
      }
      let itemNames = names + [name]
      switch opened.kind {
      case .folder:
        guard info.st_mode & S_IFMT != S_IFLNK, itemNames.count < Path.maxDepth, asker.seesDropBoxes || !Self.isDropBox(name) else {
          continue
        }
        size += UInt64(Self.folderItemHeader(itemNames, isFolder: true).count)
      case .file:
        let plan = HotlineServerFlattened.Plan(item: item, comment: Self.comment(of: opened.file.fd), resume: nil)
        size += UInt64(Self.folderItemHeader(itemNames, isFolder: false).count) + 4 + UInt64(plan.size)
      }
      items.append(FolderItem(names: itemNames, isFolder: opened.kind == .folder))
      guard items.count <= Self.maxFolderItems, size <= UInt64(UInt32.max) else {
        throw HotlineServerShareFailure.tooBig
      }
      if opened.kind == .folder {
        try self.walk(opened.file, from: itemNames, as: asker, into: &items, size: &size)
      }
    }
  }

  /// A file in a folder being downloaded, by its names from that folder down, open to send, or nil
  /// if it's gone, or isn't one that can be sent now.
  func outgoing(_ names: [String], in folder: Open, as asker: Asker) -> (file: Open, item: Item, comment: String)? {
    var current = folder
    for (index, name) in names.enumerated() {
      guard Self.isShown(name), let opened = self.open(name, in: current.fd),
            asker.seesDropBoxes || !(opened.viaDropBox || (opened.kind == .folder && Self.isDropBox(name))) else {
        return nil
      }
      if index == names.count - 1 {
        guard opened.kind == .file, let item = self.item(opened.file, kind: .file, named: name) else {
          return nil
        }
        return (opened.file, item, Self.comment(of: opened.file.fd))
      }
      guard opened.kind == .folder else {
        return nil
      }
      current = opened.file
    }
    return nil
  }

  /// What comes before each item in a folder transfer: how long the rest is, whether it's a folder,
  /// and its path from the folder down, in Mac OS Roman, as clients read it, with names as shown.
  static func folderItemHeader(_ names: [String], isFolder: Bool) -> Data {
    var body: [UInt8] = []
    body.append(UInt16(isFolder ? 1 : 0), endian: .big)
    body.append(UInt16(names.count), endian: .big)
    for name in names {
      let bytes = HotlineTextEncoding.macOSRoman.bytes(Self.shownName(name), limit: 255)
      body.append(contentsOf: [0, 0, UInt8(bytes.count)])
      body.append(contentsOf: bytes)
    }
    var header: [UInt8] = []
    header.append(UInt16(body.count), endian: .big)
    return Data(header + body)
  }

  /// Opens the folder a folder upload goes into, once it's checked again that the upload's
  /// allowed, making it if it isn't there yet.
  func receivingFolder(named name: String, in path: Path, merging: Bool, as asker: Asker) throws -> (folder: Open, shownPath: String) {
    let incoming = try self.incoming(named: name, in: path, resuming: false, folder: true, merging: merging, as: asker)
    return (try Self.makeFolders([incoming.diskName], in: incoming.folder), incoming.shownPath)
  }

  /// Makes the folders `names`, from `folder` down, adding to any there already, but never going
  /// through a link, or anything that isn't a folder, and gives back the last, open.
  static func makeFolders(_ names: [String], in folder: Open) throws -> Open {
    var current = folder
    for name in names {
      if mkdirat(current.fd, name, 0o755) != 0, errno != EEXIST {
        throw Self.failure(errno)
      }
      guard let next = Open(openat(current.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)) else {
        throw HotlineServerShareFailure.exists
      }
      current = next
    }
    return current
  }

  /// What a folder upload does about a file in it: passes it by, as it's there already, picks up
  /// the part of it that's there from an upload that didn't finish, or takes all of it.
  enum Arrival: Sendable, Equatable {
    case there
    case partly(HotlineFileResumeData)
    case new
  }

  static func arrival(of diskName: String, in folder: Open) -> Arrival {
    var info = stat()
    if fstatat(folder.fd, diskName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
      return .there
    }
    if let partial = Self.openPartial(Self.partialName(for: diskName), in: folder.fd, writing: false) {
      let sizes = HotlineServerFlattened.sizes(of: partial.fd)
      return .partly(HotlineFileResumeData(dataOffset: UInt32(clamping: sizes.data), resourceOffset: UInt32(clamping: sizes.resource)))
    }
    return .new
  }

  /// An upload that hasn't finished, `name` in the folder `dir`, open, if it's a plain file, and
  /// never what a link leads to.
  static func openPartial(_ name: String, in dir: Int32, writing: Bool) -> Open? {
    guard let file = Open(openat(dir, name, (writing ? O_WRONLY : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)) else {
      return nil
    }
    var info = stat()
    guard fstat(file.fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      return nil
    }
    return file
  }

  // MARK: - Finding

  /// A folder a path leads to, open, with each folder's name on disk on the way, and whether it's
  /// a drop box or inside one.
  struct Place {
    let folder: Open
    let names: [String]
    let isDropBox: Bool
    let isInsideDropBox: Bool
  }

  /// Something a request names, found and open, with the folder it's in.
  struct Found {
    let folder: Open
    let folderNames: [String]
    let file: Open
    let diskName: String
    let item: Item

    var shownPath: String {
      HotlineServerShare.shownPath(self.folderNames + [self.diskName])
    }
  }

  /// The folder at `path`, walked to a level at a time, or `notFound`.
  func place(_ path: Path, as asker: Asker) throws -> Place {
    guard var current = Open(dup(self.root)) else {
      throw HotlineServerShareFailure.notFound
    }
    var names: [String] = []
    var insideDropBox = false
    var linkedIntoDropBox = false
    for part in path.components {
      if let last = names.last, Self.isDropBox(last) {
        insideDropBox = true
      }
      guard let name = self.match(part, in: current.fd, encoding: asker.encoding, partial: false),
            let opened = self.open(name, in: current.fd), opened.kind == .folder else {
        throw HotlineServerShareFailure.notFound
      }
      // A link that leads into a drop box counts as going through one.
      if opened.viaDropBox {
        linkedIntoDropBox = true
      }
      names.append(name)
      current = opened.file
    }
    let isDropBox = names.last.map(Self.isDropBox) ?? false
    return Place(folder: current, names: names, isDropBox: isDropBox && !linkedIntoDropBox, isInsideDropBox: insideDropBox || linkedIntoDropBox)
  }

  /// `name` in the folder at `path`, open, or `notFound`. Inside a drop box, only someone who can
  /// see into drop boxes finds anything. Uploads that haven't finished are found under the names
  /// they'll have, when `partialToo`.
  func find(_ name: [UInt8], in path: Path, as asker: Asker, partialToo: Bool) throws -> Found {
    let place = try self.place(path, as: asker)
    if place.isDropBox || place.isInsideDropBox, !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
    }
    if let diskName = self.match(name, in: place.folder.fd, encoding: asker.encoding, partial: false),
       let opened = self.open(diskName, in: place.folder.fd),
       let item = self.item(opened.file, kind: opened.kind, named: diskName) {
      if opened.viaDropBox, !asker.seesDropBoxes {
        throw HotlineServerShareFailure.dropBox
      }
      return Found(folder: place.folder, folderNames: place.names, file: opened.file, diskName: diskName, item: item)
    }
    if partialToo, let partialName = self.match(name, in: place.folder.fd, encoding: asker.encoding, partial: true),
       let opened = self.open(partialName, in: place.folder.fd), opened.kind == .file,
       let final = Self.uploadName(ofPartial: partialName),
       var item = self.item(opened.file, kind: .file, named: final) {
      item.isPartial = true
      item.type = HotlineServerFileTypes.code("HTft")
      item.creator = HotlineServerFileTypes.code("HTLC")
      return Found(folder: place.folder, folderNames: place.names, file: opened.file, diskName: partialName, item: item)
    }
    throw HotlineServerShareFailure.notFound
  }

  /// The name on disk of what `part` names in the folder `dir`, as a client would have it from a
  /// listing: the same name, in UTF-8 or as it writes, or, failing that, in lossy Mac OS Roman,
  /// as clients send what they can't spell that way, with "?" for it. Only what's shown matches,
  /// or, for `partial`, only uploads that haven't finished, by the names they'll have.
  func match(_ part: [UInt8], in dir: Int32, encoding: HotlineTextEncoding, partial: Bool) -> String? {
    let readings = Self.readings(of: part, encoding: encoding)
    var lossy: String?
    for name in self.names(in: dir) {
      let shown: String
      if partial {
        guard let final = Self.uploadName(ofPartial: name) else {
          continue
        }
        shown = Self.shownName(final)
      } else {
        guard Self.isShown(name) else {
          continue
        }
        shown = Self.shownName(name)
      }
      if readings.contains(shown) {
        return name
      }
      if lossy == nil, encoding.bytes(shown) == part || HotlineTextEncoding.macOSRoman.bytes(shown) == part {
        lossy = name
      }
    }
    return lossy
  }

  /// The names in a folder as they are on disk, as many as `maxRead`, leaving out any that aren't
  /// UTF-8, which can't be told apart.
  func names(in dir: Int32) -> [String] {
    let copy = dup(dir)
    guard copy >= 0 else {
      return []
    }
    guard let stream = fdopendir(copy) else {
      close(copy)
      return []
    }
    defer { closedir(stream) }
    // A copy shares where reading's got to, so it starts from the top.
    rewinddir(stream)
    var names: [String] = []
    while names.count < Self.maxRead, let entry = readdir(stream) {
      let length = Int(entry.pointee.d_namlen)
      let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
        String(validating: raw.prefix(length), as: UTF8.self)
      }
      guard let name, name != ".", name != ".." else {
        continue
      }
      names.append(name)
    }
    return names
  }

  /// What can be opened.
  enum Kind {
    case file
    case folder
  }

  /// `name` in the folder `dir`, opened: a plain file or folder, or what a symlink inside leads
  /// to, and whether that's inside a drop box. Nil for anything else, or that's gone.
  func open(_ name: String, in dir: Int32, links: Int = 0) -> (file: Open, kind: Kind, viaDropBox: Bool)? {
    var info = stat()
    guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      return nil
    }
    switch info.st_mode & S_IFMT {
    case S_IFDIR:
      guard let folder = Open(openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)) else {
        return nil
      }
      return (folder, .folder, false)
    case S_IFREG:
      // Without waiting, in case something else is put in its place.
      guard let file = Open(openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)) else {
        return nil
      }
      var check = stat()
      guard fstat(file.fd, &check) == 0, check.st_mode & S_IFMT == S_IFREG else {
        return nil
      }
      return (file, .file, false)
    case S_IFLNK:
      guard links < Self.maxLinks, let target = self.linkTarget(name, in: dir) else {
        return nil
      }
      return self.open(target, links: links + 1)
    default:
      return nil
    }
  }

  /// What `names`, from the shared folder down, leads to, walked again a level at a time, and
  /// whether it's inside a drop box. Nothing hidden is gone through.
  private func open(_ names: [String], links: Int) -> (file: Open, kind: Kind, viaDropBox: Bool)? {
    guard !names.isEmpty, var current = Open(dup(self.root)) else {
      return nil
    }
    var viaDropBox = false
    for (index, name) in names.enumerated() {
      guard Self.isShown(name), let opened = self.open(name, in: current.fd, links: links) else {
        return nil
      }
      // Through a drop box, or to one.
      viaDropBox = viaDropBox || opened.viaDropBox || (opened.kind == .folder && Self.isDropBox(name))
      if index == names.count - 1 {
        return (opened.file, opened.kind, viaDropBox)
      }
      guard opened.kind == .folder else {
        return nil
      }
      current = opened.file
    }
    return nil
  }

  /// Where a symlink in `dir` leads, as names from the shared folder down, when that's inside it.
  /// Nil for one leading outside it, to the shared folder itself, or nowhere.
  func linkTarget(_ name: String, in dir: Int32) -> [String]? {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
    let count = readlinkat(dir, name, &buffer, Int(PATH_MAX))
    guard count > 0 else {
      return nil
    }
    let target = String(decoding: buffer[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    guard let folder = Self.path(of: dir), let rootPath = Self.path(of: self.root),
          let real = Self.realPath(target.hasPrefix("/") ? target : folder + "/" + target),
          let root = Self.realPath(rootPath), root != "/", real.hasPrefix(root + "/") else {
      return nil
    }
    return real.dropFirst(root.count + 1).split(separator: "/").map(String.init)
  }

  /// What's known about something open, by the name it's listed as. Nil for what isn't shown: an
  /// item Finder hides, a Finder alias, or a file too big to send.
  func item(_ opened: Open, kind: Kind, named name: String) -> Item? {
    var info = stat()
    guard fstat(opened.fd, &info) == 0 else {
      return nil
    }
    var finder = [UInt8](repeating: 0, count: 32)
    let finderSize = fgetxattr(opened.fd, "com.apple.FinderInfo", &finder, 32, 0, 0)
    let flags = finderSize >= 10 ? UInt16(finder[8]) << 8 | UInt16(finder[9]) : 0
    // Hidden by Finder.
    if flags & 0x4000 != 0 {
      return nil
    }
    let created = Self.date(info.st_birthtimespec)
    let modified = Self.date(info.st_mtimespec)
    switch kind {
    case .folder:
      return Item(
        name: Self.shownName(name), isFolder: true, type: HotlineServerFileTypes.code("fldr"), creator: 0,
        dataSize: 0, resourceSize: 0, itemCount: Self.itemCount(opened.fd), created: created, modified: modified, isPartial: false
      )
    case .file:
      // A Finder alias, which is no use to anyone elsewhere.
      if flags & 0x8000 != 0 {
        return nil
      }
      let dataSize = UInt64(max(0, info.st_size))
      let resourceSize = UInt64(max(0, fgetxattr(opened.fd, Self.resourceForkName, nil, 0, 0, 0)))
      guard dataSize + resourceSize <= Self.largestFile else {
        return nil
      }
      var type: UInt32 = 0
      var creator: UInt32 = 0
      if finderSize >= 8 {
        type = finder[0..<4].reduce(0) { $0 << 8 | UInt32($1) }
        creator = finder[4..<8].reduce(0) { $0 << 8 | UInt32($1) }
      }
      if type == 0 {
        (type, creator) = HotlineServerFileTypes.codes(forName: name)
      }
      return Item(
        name: Self.shownName(name), isFolder: false, type: type, creator: creator,
        dataSize: dataSize, resourceSize: resourceSize, itemCount: 0, created: created, modified: modified, isPartial: false
      )
    }
  }

  // MARK: - Names

  /// The extended attribute macOS keeps a resource fork in.
  static let resourceForkName = "com.apple.ResourceFork"
  /// The one Finder comments are kept in, as a property list of the text.
  static let commentName = "com.apple.metadata:kMDItemFinderComment"
  /// What's added to an upload's name while it's coming in.
  static let partialSuffix = ".hotline-upload"

  /// Whether a name on disk is shown: not hidden with a "." as Unix hides things, nor Finder's own
  /// custom icon file.
  static func isShown(_ name: String) -> Bool {
    !name.hasPrefix(".") && name != "Icon\r" && !name.isEmpty
  }

  /// A name on disk as it's shown, with ":" as "/", as Finder shows it, since a classic Mac's names
  /// had "/" in them and never ":".
  static func shownName(_ name: String) -> String {
    name.replacingOccurrences(of: ":", with: "/")
  }

  /// A path from the shared folder, as names are shown, as the server's activity says it.
  static func shownPath(_ names: [String]) -> String {
    names.map(Self.shownName).joined(separator: "/")
  }

  /// The name on disk for something new named `name`, or nil for one that can't be: empty, "." or
  /// "..", hidden, with a control character or ":" in it, or longer than a name on disk can be.
  /// A "/" is kept as ":", as Finder does.
  public static func diskName(for name: String) -> String? {
    guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix("."),
          !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0 == ":" }),
          name.utf8.count <= 255 else {
      return nil
    }
    return name.replacingOccurrences(of: "/", with: ":")
  }

  /// The hidden name an upload has while it's coming in.
  static func partialName(for diskName: String) -> String {
    "." + diskName + Self.partialSuffix
  }

  /// The name an upload coming in as `name` will have, or nil if `name` isn't one.
  static func uploadName(ofPartial name: String) -> String? {
    guard name.hasPrefix("."), name.hasSuffix(Self.partialSuffix), name.count > 1 + Self.partialSuffix.count else {
      return nil
    }
    let final = String(name.dropFirst().dropLast(Self.partialSuffix.count))
    return Self.isShown(final) ? final : nil
  }

  /// Whether a folder's a drop box, as classic servers tell: "drop box" anywhere in its name.
  public static func isDropBox(_ name: String) -> Bool {
    Self.shownName(name).range(of: "drop box", options: .caseInsensitive) != nil
  }

  /// Whether a folder takes uploads from anyone who can upload, as classic servers tell: "upload"
  /// anywhere in its name, or a drop box.
  public static func takesUploads(_ name: String) -> Bool {
    Self.shownName(name).range(of: "upload", options: .caseInsensitive) != nil || Self.isDropBox(name)
  }

  /// What a client could mean by `bytes`: the name in UTF-8, if it is, as it writes, and in Mac OS
  /// Roman, which every byte is.
  static func readings(of bytes: [UInt8], encoding: HotlineTextEncoding) -> [String] {
    var readings: [String] = []
    if let utf8 = String(validating: bytes, as: UTF8.self) {
      readings.append(utf8)
    }
    if encoding == .shiftJIS, let japanese = String(bytes: bytes, encoding: .shiftJIS) {
      readings.append(japanese)
    }
    if let roman = String(bytes: bytes, encoding: .macOSRoman) {
      readings.append(roman)
    }
    return readings
  }

  // MARK: - On Disk

  /// Something open, closed once nothing needs it.
  final class Open: @unchecked Sendable {
    let fd: Int32

    init?(_ fd: Int32) {
      guard fd >= 0 else {
        return nil
      }
      self.fd = fd
    }

    deinit {
      close(self.fd)
    }
  }

  /// Where something open is now, by path.
  static func path(of fd: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(fd, F_GETPATH, &buffer) == 0 else {
      return nil
    }
    return String(cString: buffer)
  }

  /// A path with every symlink in it followed, or nil for one that leads nowhere.
  static func realPath(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else {
      return nil
    }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  /// How many things a folder has, as the file system counts them, without reading through it.
  static func itemCount(_ fd: Int32) -> UInt32 {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.dirattr = attrgroup_t(ATTR_DIR_ENTRYCOUNT)
    var reply: (length: UInt32, count: UInt32) = (0, 0)
    let result = withUnsafeMutableBytes(of: &reply) { buffer in
      fgetattrlist(fd, &request, buffer.baseAddress, buffer.count, 0)
    }
    return result == 0 ? reply.count : 0
  }

  /// The Finder comment on something open, or "" for none.
  static func comment(of fd: Int32) -> String {
    let size = fgetxattr(fd, Self.commentName, nil, 0, 0, 0)
    guard size > 0, size <= 64 * 1024 else {
      return ""
    }
    var bytes = [UInt8](repeating: 0, count: size)
    guard fgetxattr(fd, Self.commentName, &bytes, size, 0, 0) == size,
          let comment = try? PropertyListSerialization.propertyList(from: Data(bytes), format: nil) as? String else {
      return ""
    }
    return comment
  }

  /// Sets the Finder comment on something open, or clears it for "".
  static func setComment(_ comment: String, on fd: Int32) {
    guard !comment.isEmpty, let data = try? PropertyListSerialization.data(fromPropertyList: comment, format: .binary, options: 0) else {
      fremovexattr(fd, Self.commentName, 0)
      return
    }
    _ = data.withUnsafeBytes { fsetxattr(fd, Self.commentName, $0.baseAddress, data.count, 0, 0) }
  }

  /// Space free on the disk something open is on, in bytes.
  static func freeSpace(on fd: Int32) -> Int64? {
    var info = statfs()
    guard fstatfs(fd, &info) == 0 else {
      return nil
    }
    return Int64(clamping: UInt64(info.f_bavail) &* UInt64(info.f_bsize))
  }

  static func date(_ time: timespec) -> Date {
    Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
  }

  /// A date as Hotline sends it: its year, no milliseconds, then the seconds since that year began,
  /// in GMT, which every client reads right.
  static func hotlineDate(_ date: Date) -> Data {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "GMT") ?? .current
    let year = min(max(calendar.component(.year, from: date), 1904), Int(UInt16.max))
    let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)) ?? date
    var bytes: [UInt8] = []
    bytes.append(UInt16(year), endian: .big)
    bytes.append(UInt16(0), endian: .big)
    bytes.append(UInt32(clamping: Int(date.timeIntervalSince(start).rounded(.down))), endian: .big)
    return Data(bytes)
  }

  /// What went wrong, from the system's `errno`, as it's told.
  static func failure(_ code: Int32) -> HotlineServerShareFailure {
    switch code {
    case EEXIST, ENOTEMPTY:
      .exists
    case ENOENT:
      .notFound
    case EXDEV:
      .otherDisk
    case ENOSPC, EDQUOT:
      .noRoom
    case EINVAL:
      .intoItself
    case ENAMETOOLONG, EILSEQ:
      .badName
    default:
      .couldNot(String(cString: strerror(code)))
    }
  }
}

/// Why something couldn't be done in a shared folder.
public enum HotlineServerShareFailure: Error, Equatable {
  /// Nothing by that name is there, or what's there can't be shown.
  case notFound
  /// It's in a drop box, and they can't see into drop boxes.
  case dropBox
  /// The server doesn't let anyone change its files.
  case changesOff
  /// Their account doesn't let them.
  case notAllowed(Action)
  /// Something's already called that.
  case exists
  /// That name can't be used.
  case badName
  /// A folder can't go inside itself.
  case intoItself
  /// Things can't be moved to another disk.
  case otherDisk
  /// Uploads only go to folders for them, and their account can't upload anywhere.
  case notForUploads
  /// It would leave too little space free.
  case noRoom
  /// It has more in it than one transfer can.
  case tooBig
  /// The system's reason.
  case couldNot(String)

  /// What their account would have to let them do.
  public enum Action: Sendable, Equatable {
    case renameFiles, renameFolders
    case commentFiles, commentFolders
    case deleteFiles, deleteFolders
    case moveFiles, moveFolders
    case makeFolders
    case downloadFiles, downloadFolders
    case uploadFiles, uploadFolders
  }
}
#endif
