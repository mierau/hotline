#if os(macOS)
import Darwin
import Foundation
import Synchronization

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
  /// Held while names change: renaming, moving, deleting, making folders, and uploads starting and
  /// finishing. Each looks at what's there and acts on it under it, so no one else's change can
  /// come in between, and swap what was checked for something else.
  private let changing = ChangeLock()
  /// Its path with every symlink on the way followed, for where it was last, which is worked out
  /// again once it's moved.
  private let realRootPath = Mutex<(path: String, real: String)?>(nil)
  /// What's been read of its folders, kept until they change, so listing a folder again, or
  /// finding a name in it, reads nothing from the disk, and what watches for changes, while it's
  /// shared.
  let index: HotlineServerShareIndex
  private let watcher: HotlineServerShareWatcher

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
    let index = HotlineServerShareIndex()
    self.index = index
    self.watcher = HotlineServerShareWatcher(root: fd, index: index)
  }

  deinit {
    self.watcher.stop()
    close(self.root)
  }

  /// Watches the folder for changes, so what's read of it is kept until it changes, and reads all
  /// of it into the index, from the top down, in the background, as a server starts sharing it.
  /// A folder that isn't on this Mac's own disks isn't watched, and what's read of it is kept for a
  /// moment, as before.
  public func startIndexing() {
    self.watcher.start(self)
  }

  /// Stops watching for changes, as a server stops sharing it, and forgets what's kept.
  public func stopIndexing() {
    self.watcher.stop()
  }

  /// Whether changes to it are being watched.
  public var isWatched: Bool {
    self.watcher.isWatching
  }

  /// Where the shared folder is now, with every symlink on the way followed, as links inside it
  /// are checked against.
  func realRoot() -> String? {
    guard let path = Self.path(of: self.root) else {
      return nil
    }
    if let kept = self.realRootPath.withLock({ $0 }), kept.path == path {
      return kept.real
    }
    guard let real = Self.realPath(path) else {
      return nil
    }
    self.realRootPath.withLock { $0 = (path, real) }
    return real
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

  /// Who's asking: what their account lets them do, and how they write names.
  public struct Asker: Sendable {
    public var access: HotlineUserAccessOptions
    public var encoding: HotlineTextEncoding
    /// Whether how they write is sure, rather than guessed from their client.
    public var isSure: Bool
    /// Who they are, as uploads they start are marked with: their account, or where they're from.
    public var person: String

    public init(access: HotlineUserAccessOptions, encoding: HotlineTextEncoding = .utf8, isSure: Bool = false, person: String = "") {
      self.access = access
      self.encoding = encoding
      self.isSure = isSure
      self.person = person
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
    // What's in a drop box for someone who can't see into it is theirs alone, so it's read for them.
    if place.isDropBox, !asker.seesDropBoxes {
      return self.items(in: place.folder, as: asker, onlyPartial: true).items
    }
    if let contents = self.contents(of: place.folder) {
      return self.listing(contents, in: place.folder, as: asker)
    }
    return self.items(in: place.folder, as: asker, onlyPartial: false).items
  }

  /// What's in a folder, as the index keeps it: everything shown in it, apart from links, as it's
  /// shown to someone who can see into drop boxes, sorted as Finder sorts, and the names of links,
  /// which are followed as each listing's made, as where they lead can change apart from it.
  struct Contents: Sendable, Equatable {
    var items: [Item]
    var links: [String]
  }

  /// What's in `folder`, kept by the index, read and kept when it isn't, or nil when it's read as
  /// each listing's made: while uploads are going into it, which grow as they're listed, as before,
  /// or on a disk that can't be read many at a time.
  func contents(of folder: Open) -> Contents? {
    if let kept = self.index.folder(folder.fd) {
      return kept.contents
    }
    guard let identity = self.index.willRead(folder.fd) else {
      return nil
    }
    guard let entries = self.entries(in: folder.fd) else {
      self.index.didntKeep(identity)
      return nil
    }
    var contents: Contents? = Contents(items: [], links: [])
    var folders: [UInt64] = []
    var subfolders: [String] = []
    for entry in entries {
      if Self.uploadName(ofPartial: entry.name) != nil {
        contents = nil
      }
      if entry.kind == .folder {
        folders.append(entry.fileID)
      }
      guard Self.isShown(entry.name) else {
        continue
      }
      switch entry.kind {
      case .file:
        if let item = Self.item(entry, kind: .file) {
          contents?.items.append(item)
        }
      case .folder:
        if let item = Self.item(entry, kind: .folder) {
          contents?.items.append(item)
          subfolders.append(entry.name)
        }
      case .link:
        contents?.links.append(entry.name)
      case .unreadable, .other:
        continue
      }
    }
    contents?.items.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    self.index.keep(
      identity, names: entries.map(\.name), contents: contents, folders: folders, subfolders: subfolders,
      isLocal: HotlineServerShareWatcher.isLocal(folder.fd)
    )
    return contents
  }

  /// Reads every folder in it that the index doesn't keep into the index, from the top down, a
  /// level at a time, while `going` says to, and the index has room. Links, folders Finder hides,
  /// and anything past `Path.maxDepth` are passed by, as they're never listed.
  func readAhead(while going: () -> Bool) {
    var waiting: [[String]] = [[]]
    var next = 0
    while next < waiting.count, going(), self.index.hasRoom {
      let names = waiting[next]
      next += 1
      if next >= 1_024 {
        waiting.removeFirst(next)
        next = 0
      }
      guard let folder = self.folder(at: names) else {
        continue
      }
      _ = self.contents(of: folder)
      guard names.count + 1 < Path.maxDepth, let kept = self.index.folder(folder.fd) else {
        continue
      }
      waiting += kept.subfolders.map { names + [$0] }
    }
  }

  /// The folder at `names`, from the shared folder down, opened a level at a time, never through a
  /// link, or into a folder Finder hides, or nil.
  func folder(at names: [String]) -> Open? {
    guard var current = Open(dup(self.root)) else {
      return nil
    }
    for name in names {
      guard Self.isShown(name), let next = Open(openat(current.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)), !Self.isHidden(next) else {
        return nil
      }
      current = next
    }
    return current
  }

  /// A listing for `asker` from what the index keeps: a drop box shown as empty to someone who
  /// can't see into it, and links followed now, put where Finder sorts them, unless they lead into
  /// a drop box they can't see into, or outside.
  func listing(_ contents: Contents, in folder: Open, as asker: Asker) -> [Item] {
    var items = contents.items
    if !asker.seesDropBoxes {
      for index in items.indices where items[index].isFolder {
        Self.hideInside(of: &items[index], named: items[index].name, from: asker)
      }
    }
    guard !contents.links.isEmpty else {
      return Array(items.prefix(Self.maxListed))
    }
    // Followed, then sorted, then put among the rest, each after anything it sorts with.
    var linked: [Item] = []
    for name in contents.links {
      guard let opened = self.open(name, in: folder.fd), !(opened.viaDropBox && !asker.seesDropBoxes),
            var item = self.item(opened.file, kind: opened.kind, named: name) else {
        continue
      }
      Self.hideInside(of: &item, named: name, from: asker)
      linked.append(item)
    }
    linked.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    var merged: [Item] = []
    merged.reserveCapacity(items.count + linked.count)
    var next = 0
    for link in linked {
      while next < items.count, items[next].name.localizedStandardCompare(link.name) != .orderedDescending {
        merged.append(items[next])
        next += 1
      }
      merged.append(link)
    }
    merged += items[next...]
    return Array(merged.prefix(Self.maxListed))
  }

  /// What's in `folder`, as a listing has it for `asker`, read from the disk, with whether uploads
  /// are going into it. What's in it is read in one call for many at a time, or, `oneByOne`, or on
  /// a disk that can't, by opening each thing in it, as it once always was, which tests compare.
  func items(in folder: Open, as asker: Asker, onlyPartial: Bool, oneByOne: Bool = false) -> (items: [Item], isChanging: Bool) {
    var items: [Item] = []
    var partial: [Item] = []
    let staleBefore = Date.now.addingTimeInterval(-Self.partialKeptFor)
    // An upload that hasn't finished, under the name it'll have, unless it's stale, no one's marked
    // it, or it's someone else's in a drop box they can't see into.
    func addPartial(_ name: String, final: String) {
      guard let opened = self.open(name, in: folder.fd), opened.kind == .file,
            var item = self.item(opened.file, kind: .file, named: final) else {
        return
      }
      // One no one's picked up in a week isn't going to be, unless it's being written now.
      if item.modified < staleBefore {
        self.changing.withLock {
          if flock(opened.file.fd, LOCK_EX | LOCK_NB) == 0 {
            unlinkat(folder.fd, name, 0)
            self.index.changed(folder.fd)
          }
        }
        return
      }
      // One no one's marked can't be picked up again, so it isn't shown, and one sent by its name
      // takes its place. In a drop box, only whoever started it sees it, to pick it up again.
      let uploader = Self.uploader(of: opened.file.fd)
      if uploader == nil || (onlyPartial && uploader != asker.person) {
        return
      }
      item.isPartial = true
      item.type = HotlineServerFileTypes.code("HTft")
      item.creator = HotlineServerFileTypes.code("HTLC")
      item.resourceSize = 0
      partial.append(item)
    }
    // Anything else, as it's shown, unless it's a link that leads into a drop box they can't see
    // into, or isn't shown at all.
    func add(_ item: Item?, named name: String) {
      guard var item else {
        return
      }
      Self.hideInside(of: &item, named: name, from: asker)
      items.append(item)
    }
    if !oneByOne, let entries = self.entries(in: folder.fd) {
      for entry in entries {
        if let final = Self.uploadName(ofPartial: entry.name) {
          addPartial(entry.name, final: final)
          continue
        }
        guard !onlyPartial, Self.isShown(entry.name) else {
          continue
        }
        switch entry.kind {
        case .file:
          add(Self.item(entry, kind: .file), named: entry.name)
        case .folder:
          add(Self.item(entry, kind: .folder), named: entry.name)
        case .link:
          // Followed, as before, only to somewhere inside.
          if let opened = self.open(entry.name, in: folder.fd), !(opened.viaDropBox && !asker.seesDropBoxes) {
            add(self.item(opened.file, kind: opened.kind, named: entry.name), named: entry.name)
          }
        case .unreadable, .other:
          continue
        }
      }
    } else {
      for name in self.names(in: folder.fd) {
        if let final = Self.uploadName(ofPartial: name) {
          addPartial(name, final: final)
          continue
        }
        guard !onlyPartial, Self.isShown(name),
              let opened = self.open(name, in: folder.fd),
              !(opened.viaDropBox && !asker.seesDropBoxes) else {
          continue
        }
        add(self.item(opened.file, kind: opened.kind, named: name), named: name)
      }
    }
    // An upload that hasn't finished is listed only while nothing else has its name.
    let names = Set(items.map(\.name))
    items += partial.filter { !names.contains($0.name) }
    items.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    return (Array(items.prefix(Self.maxListed)), !partial.isEmpty)
  }

  /// A lock held while names change.
  final class ChangeLock: Sendable {
    private let lock = NSLock()

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
      self.lock.lock()
      defer {
        self.lock.unlock()
      }
      return try body()
    }
  }

  /// What's known about `name` in the folder at `path`, and its Finder comment.
  public func info(of name: [UInt8], in path: Path, as asker: Asker) throws -> (item: Item, comment: String) {
    let found = try self.find(name, in: path, as: asker, partialToo: true)
    var item = found.item
    Self.hideInside(of: &item, named: found.diskName, from: asker)
    return (item, Self.comment(of: found.file.fd))
  }

  /// A drop box shows as empty, and unchanged since it was made, to someone who can't see into it,
  /// as how much is in it, and when that last changed, is part of what's in it.
  static func hideInside(of item: inout Item, named name: String, from asker: Asker) {
    if item.isFolder, !asker.seesDropBoxes, Self.isDropBox(name) {
      item.itemCount = 0
      item.modified = item.created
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
    try self.changing.withLock {
      try self.changeNow(name, in: path, newName: newName, comment: comment, as: asker)
    }
  }

  private func changeNow(_ name: [UInt8], in path: Path, newName: String?, comment: String?, as asker: Asker) throws -> Changed {
    let found = try self.find(name, in: path, as: asker, partialToo: false)
    let isFolder = found.item.isFolder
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
      self.index.changed(found.folder.fd)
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
    try self.changing.withLock {
      try self.trashNow(name, in: path, as: asker)
    }
  }

  private func trashNow(_ name: [UInt8], in path: Path, as asker: Asker) throws -> Changed {
    let found = try self.find(name, in: path, as: asker, partialToo: true)
    let isFolder = found.item.isFolder
    guard asker.access.contains(isFolder ? .canDeleteFolders : .canDeleteFiles) else {
      throw HotlineServerShareFailure.notAllowed(isFolder ? .deleteFolders : .deleteFiles)
    }
    // A drop box with everyone's in it, which someone who can't see in can't take away.
    if isFolder, Self.isDropBox(found.diskName), !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
    }
    guard let folder = Self.path(of: found.folder.fd) else {
      throw HotlineServerShareFailure.notFound
    }
    do {
      try self.moveToTrash(URL(fileURLWithPath: folder).appending(component: found.diskName))
    } catch {
      throw HotlineServerShareFailure.couldNot(error.localizedDescription)
    }
    self.index.changed(found.folder.fd)
    return Changed(isFolder: isFolder, from: found.shownPath, to: found.shownPath)
  }

  /// Makes a folder named `name` in the folder at `path`.
  public func makeFolder(named name: String, in path: Path, as asker: Asker) throws -> Changed {
    try self.changing.withLock {
      try self.makeFolderNow(named: name, in: path, as: asker)
    }
  }

  private func makeFolderNow(named name: String, in path: Path, as asker: Asker) throws -> Changed {
    let place = try self.place(path, as: asker)
    if place.isDropBox || place.isInsideDropBox, !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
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
    self.index.changed(place.folder.fd)
    let shown = Self.shownPath(place.names + [diskName])
    return Changed(isFolder: true, from: shown, to: shown)
  }

  /// Moves `name` from the folder at `path` into the folder at `destination`, keeping its name,
  /// and never over something already there.
  public func move(_ name: [UInt8], in path: Path, to destination: Path, as asker: Asker) throws -> Changed {
    try self.changing.withLock {
      try self.moveNow(name, in: path, to: destination, as: asker)
    }
  }

  private func moveNow(_ name: [UInt8], in path: Path, to destination: Path, as asker: Asker) throws -> Changed {
    let found = try self.find(name, in: path, as: asker, partialToo: false)
    let target = try self.place(destination, as: asker)
    if target.isDropBox || target.isInsideDropBox, !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
    }
    let isFolder = found.item.isFolder
    // A drop box with everyone's in it, which someone who can't see in can't take elsewhere.
    if isFolder, Self.isDropBox(found.diskName), !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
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
    self.index.changed(found.folder.fd)
    self.index.changed(target.folder.fd)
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
    /// What tells where it goes apart from anywhere else, so two uploads never go to one place: as
    /// the disk tells names apart, in any case, however their accents are typed.
    let key: String
    let resume: HotlineFileResumeData?
    let isIntoDropBox: Bool
  }

  /// Where an upload of `name` into the folder at `path` goes, if it's allowed there: changes
  /// allowed, an account that can upload, and, unless it can upload anywhere, a folder for
  /// uploads, as classic servers have it, which the shared folder itself never is. Into a drop
  /// box is fine, but not anywhere inside one, for someone who can't see into them. Nothing's
  /// ever replaced. Only an upload that's marked as theirs and hasn't finished is picked up again:
  /// a file's, when that's asked, with `resuming`, or a folder's, whether or not it's asked, as
  /// there's no starting a folder over.
  func incoming(named name: String, in path: Path, resuming: Bool, folder: Bool = false, as asker: Asker) throws -> Incoming {
    let place = try self.place(path, as: asker)
    if place.isInsideDropBox, !asker.seesDropBoxes {
      throw HotlineServerShareFailure.dropBox
    }
    // A folder's files go with it, so it takes both.
    let needed: HotlineUserAccessOptions = folder ? [.canUploadFolders, .canUploadFiles] : .canUploadFiles
    guard asker.access.isSuperset(of: needed) else {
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
      // Only a folder upload of theirs that hasn't finished is added to, passing by what's in it
      // already. Anything else has the name, and in a drop box they can't see into, that's all
      // they're told.
      guard folder, info.st_mode & S_IFMT == S_IFDIR,
            let there = Open(openat(place.folder.fd, diskName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)),
            Self.isUnfinished(there, by: asker) else {
        throw HotlineServerShareFailure.exists
      }
      // Adding to a drop box would tell what's in it.
      if !asker.seesDropBoxes, Self.isDropBox(diskName) {
        throw HotlineServerShareFailure.dropBox
      }
    }
    guard let folderPath = Self.path(of: place.folder.fd) else {
      throw HotlineServerShareFailure.notFound
    }
    // Someone else's upload of it that hasn't finished is theirs to pick up again.
    if !resuming, !folder, let old = Self.openPartial(Self.partialName(for: diskName), in: place.folder.fd, writing: false), Self.isSomeoneElses(old, asker) {
      throw HotlineServerShareFailure.exists
    }
    var resume: HotlineFileResumeData?
    if resuming {
      // Only by whoever started it. Someone else's has the name, and one no one's marked isn't
      // shown, as no one can pick it up.
      guard let partial = Self.openPartial(Self.partialName(for: diskName), in: place.folder.fd, writing: false) else {
        throw HotlineServerShareFailure.notFound
      }
      guard Self.isTheirs(partial, asker) else {
        throw Self.isSomeoneElses(partial, asker) ? HotlineServerShareFailure.exists : HotlineServerShareFailure.notFound
      }
      resume = Self.resumeData(of: partial)
    }
    return Incoming(
      folder: place.folder, diskName: diskName, shownPath: Self.shownPath(place.names + [diskName]),
      key: Self.uploadKey(folderPath + "/" + diskName), resume: resume, isIntoDropBox: place.isDropBox
    )
  }

  /// A place an upload goes, as the disk tells names apart: in any case, however accents are typed.
  static func uploadKey(_ path: String) -> String {
    path.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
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
  /// A new one starts from nothing, letting go of any of theirs that didn't finish, or one no one
  /// marked, but not of one someone else started, or one that's being written. One picked up
  /// again, from `resume`, has to have just what it was said to.
  func receiving(named name: String, in path: Path, resume: HotlineFileResumeData?, as asker: Asker) throws -> Receiving {
    try self.changing.withLock {
      let incoming = try self.incoming(named: name, in: path, resuming: resume != nil, as: asker)
      if resume == nil {
        try self.letGoOfPartial(incoming.diskName, in: incoming.folder, as: asker)
      }
      return try self.openReceiving(incoming.diskName, in: incoming.folder, shownPath: incoming.shownPath, resume: resume, as: asker)
    }
  }

  /// The same, for a file in a folder being uploaded, into `folder`, which the upload has made, or
  /// found, as it goes.
  func receiving(_ diskName: String, in folder: Open, shownPath: String, resume: HotlineFileResumeData?, as asker: Asker) throws -> Receiving {
    try self.changing.withLock {
      if resume == nil {
        try self.letGoOfPartial(diskName, in: folder, as: asker)
      }
      return try self.openReceiving(diskName, in: folder, shownPath: shownPath, resume: resume, as: asker)
    }
  }

  /// Lets go of an upload of `diskName` into `folder` that didn't finish, for a new one to start
  /// from nothing: theirs, or one no one marked, but never someone else's, or one being written.
  private func letGoOfPartial(_ diskName: String, in folder: Open, as asker: Asker) throws {
    let partialName = Self.partialName(for: diskName)
    guard let old = Self.openPartial(partialName, in: folder.fd, writing: false) else {
      return
    }
    guard !Self.isSomeoneElses(old, asker) else {
      throw HotlineServerShareFailure.exists
    }
    guard flock(old.fd, LOCK_EX | LOCK_NB) == 0 else {
      throw HotlineServerShareFailure.busy
    }
    unlinkat(folder.fd, partialName, 0)
  }

  /// Opens the file an upload of `diskName` into `folder` is written to, locked while it's
  /// written, so no other upload writes it at once: a new one, marked as theirs, or, to pick one
  /// up again, theirs, if it has just what `resume` says.
  private func openReceiving(_ diskName: String, in folder: Open, shownPath: String, resume: HotlineFileResumeData?, as asker: Asker) throws -> Receiving {
    let partialName = Self.partialName(for: diskName)
    let file: Open
    if let resume {
      let fd = openat(folder.fd, partialName, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EXLOCK)
      guard fd >= 0 else {
        throw errno == EWOULDBLOCK ? HotlineServerShareFailure.busy : HotlineServerShareFailure.notFound
      }
      let partial = Open(fd)
      var info = stat()
      guard let partial, fstat(partial.fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            Self.isTheirs(partial, asker), Self.resumeData(of: partial) == resume else {
        throw HotlineServerShareFailure.notFound
      }
      file = partial
    } else {
      guard let created = Open(openat(folder.fd, partialName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EXLOCK, 0o600)) else {
        throw Self.failure(errno)
      }
      Self.setUploader(asker.person, on: created.fd)
      self.index.changed(folder.fd)
      file = created
    }
    return Receiving(
      folder: folder, file: file, partialName: partialName, diskName: diskName, shownPath: shownPath,
      dataOffset: UInt64(resume?.dataOffset ?? 0), resourceOffset: UInt64(resume?.resourceOffset ?? 0)
    )
  }

  /// Puts an upload that's all in where it goes, with what its info fork says about it, unless
  /// something's taken its name meanwhile, which is never replaced. It has to be the very file
  /// that was written, still by the name it was written by.
  func finish(_ receiving: Receiving, info: HotlineFileInfoFork?) throws {
    try self.changing.withLock {
      var named = stat()
      var written = stat()
      guard fstatat(receiving.folder.fd, receiving.partialName, &named, AT_SYMLINK_NOFOLLOW) == 0, fstat(receiving.file.fd, &written) == 0,
            named.st_dev == written.st_dev, named.st_ino == written.st_ino else {
        throw HotlineServerShareFailure.notFound
      }
      HotlineServerFlattened.finish(receiving.file.fd, info: info)
      guard renameatx_np(receiving.folder.fd, receiving.partialName, receiving.folder.fd, receiving.diskName, UInt32(RENAME_EXCL)) == 0 else {
        throw Self.failure(errno)
      }
      self.index.changed(receiving.folder.fd)
      // Who started it is only for picking it up again.
      fremovexattr(receiving.file.fd, Self.uploaderName, 0)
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
  /// The extended attribute an upload that hasn't finished is marked with, saying who started it:
  /// the hidden file a file's written to, or the folder a folder upload made. It's only ever on
  /// this Mac's disk, and it comes off once all of it's in.
  static let uploaderName = "co.goodmake.hotline.uploader"

  /// Who started the upload that hasn't finished open as `fd`, a file, or a folder a folder upload
  /// made, or nil for one no one's marked, as with one made in Finder. A mark that's empty is no
  /// one's too, so someone who somehow has no name is never taken for someone else.
  static func uploader(of fd: Int32) -> String? {
    var bytes = [UInt8](repeating: 0, count: 1_024)
    let size = fgetxattr(fd, Self.uploaderName, &bytes, bytes.count, 0, 0)
    guard size > 0 else {
      return nil
    }
    return String(decoding: bytes.prefix(size), as: UTF8.self)
  }

  static func setUploader(_ person: String, on fd: Int32) {
    let bytes = Array(person.utf8.prefix(1_024))
    _ = bytes.withUnsafeBytes { fsetxattr(fd, Self.uploaderName, $0.baseAddress, bytes.count, 0, 0) }
  }

  /// Whether an upload that hasn't finished is `asker`'s to pick up again: marked as theirs. One
  /// no one's marked, from a disk that can't keep the mark, or that lost it, is never picked up,
  /// though a new one of its name takes its place.
  static func isTheirs(_ partial: Open, _ asker: Asker) -> Bool {
    Self.uploader(of: partial.fd) == asker.person
  }

  /// Whether an upload that hasn't finished is someone else's: marked, but not as `asker`'s.
  static func isSomeoneElses(_ partial: Open, _ asker: Asker) -> Bool {
    Self.uploader(of: partial.fd).map { $0 != asker.person } ?? false
  }

  /// Whether `folder` was made by a folder upload of `asker`'s that hasn't all come yet: marked as
  /// theirs, and worked on in the last week, as an unfinished file's kept, after which it's as
  /// finished as it'll be. Never one Finder hides.
  static func isUnfinished(_ folder: Open, by asker: Asker, now: Date = .now) -> Bool {
    var info = stat()
    guard fstat(folder.fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, !Self.isHidden(folder),
          Self.uploader(of: folder.fd) == asker.person else {
      return false
    }
    // Marking it again as it's picked up changes it, so this is when it last was, or when what's
    // in it last changed.
    let changed = Date(timeIntervalSince1970: TimeInterval(info.st_ctimespec.tv_sec))
    return changed >= now.addingTimeInterval(-Self.partialKeptFor)
  }

  /// How much of each fork an upload that hasn't finished has.
  static func resumeData(of partial: Open) -> HotlineFileResumeData {
    let sizes = HotlineServerFlattened.sizes(of: partial.fd)
    return HotlineFileResumeData(dataOffset: UInt32(clamping: sizes.data), resourceOffset: UInt32(clamping: sizes.resource))
  }

  // MARK: - Folder Transfers

  /// The most a folder transfer can have in it, so neither end takes on more than it can.
  static let maxFolderItems = 10_000

  /// Something in a folder being downloaded: its name on disk, and the folder it's in.
  struct FolderItem: Sendable {
    /// Where the folder it's in is in the list, or -1 for the one being downloaded.
    let parent: Int32
    let name: String
    let isFolder: Bool
  }

  /// A folder to download, and everything in it, as it's sent: each folder before what's in it.
  struct OutgoingFolder: Sendable {
    let shownPath: String
    let items: [FolderItem]
    /// All that's sent, if every file's sent whole.
    let size: UInt64
  }

  /// The names from the folder being downloaded down to the item at `index`.
  static func names(of index: Int, in items: [FolderItem]) -> [String] {
    var names: [String] = []
    var current = index
    while current >= 0, current < items.count, names.count <= Path.maxDepth {
      names.append(items[current].name)
      current = Int(items[current].parent)
    }
    return names.reversed()
  }

  /// The folder `name` in the folder at `path`, and what's in it, for someone whose account lets
  /// them download folders. Throws `tooBig` for one with more in it than a transfer can have.
  func outgoingFolder(_ name: [UInt8], in path: Path, as asker: Asker) throws -> OutgoingFolder {
    let folder = try self.outgoingFolderItself(name, in: path, as: asker)
    var items: [FolderItem] = []
    var size: UInt64 = 0
    try self.walk(folder.file, parent: -1, depth: 0, pathBytes: 0, as: asker, into: &items, size: &size)
    return OutgoingFolder(shownPath: folder.shownPath, items: items, size: size)
  }

  /// The folder a folder download's from, open, and where it is, once it's checked it can be. Its
  /// files go with it, so it takes downloading both.
  func outgoingFolderItself(_ name: [UInt8], in path: Path, as asker: Asker) throws -> (file: Open, shownPath: String) {
    guard asker.access.isSuperset(of: [.canDownloadFolders, .canDownloadFiles]) else {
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
  /// by someone who can't see into them. `pathBytes` is how much its path takes in a header.
  private func walk(_ folder: Open, parent: Int32, depth: Int, pathBytes: Int, as asker: Asker, into items: inout [FolderItem], size: inout UInt64) throws {
    let shown = self.names(in: folder.fd).filter(Self.isShown)
    // Too much, found out before it's sorted, however much there is.
    guard items.count + shown.count <= Self.maxFolderItems else {
      throw HotlineServerShareFailure.tooBig
    }
    for name in shown.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
      var info = stat()
      guard fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, let opened = self.open(name, in: folder.fd),
            !(opened.viaDropBox && !asker.seesDropBoxes),
            let item = self.item(opened.file, kind: opened.kind, named: name) else {
        continue
      }
      // Its part of a header: two reserved bytes, its length, and its name.
      let nameBytes = 3 + HotlineTextEncoding.macOSRoman.bytes(Self.shownName(name), limit: 255).count
      let header = UInt64(6 + pathBytes + nameBytes)
      switch opened.kind {
      case .folder:
        guard info.st_mode & S_IFMT != S_IFLNK, depth + 1 < Path.maxDepth, asker.seesDropBoxes || !Self.isDropBox(name) else {
          continue
        }
        size += header
      case .file:
        let plan = HotlineServerFlattened.Plan(item: item, comment: Self.comment(of: opened.file.fd), resume: nil)
        size += header + 4 + UInt64(plan.size)
      }
      items.append(FolderItem(parent: parent, name: name, isFolder: opened.kind == .folder))
      guard items.count <= Self.maxFolderItems, size <= UInt64(UInt32.max) else {
        throw HotlineServerShareFailure.tooBig
      }
      if opened.kind == .folder {
        try self.walk(opened.file, parent: Int32(items.count - 1), depth: depth + 1, pathBytes: pathBytes + nameBytes, as: asker, into: &items, size: &size)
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
      guard opened.kind == .folder, !Self.isHidden(opened.file) else {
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
  /// allowed, making it if it isn't there yet, and says whether it was made. `marking` it, for
  /// one with things to come, marks it as theirs until they've all come, so if the upload stops,
  /// they can pick it up again, and only they can.
  func receivingFolder(named name: String, in path: Path, marking: Bool, as asker: Asker) throws -> (folder: Open, shownPath: String, isNew: Bool) {
    try self.changing.withLock {
      let incoming = try self.incoming(named: name, in: path, resuming: false, folder: true, as: asker)
      let made = try self.makeFoldersNow([incoming.diskName], in: incoming.folder, as: asker)
      let isNew = made.made > 0
      // The very folder that was checked, still theirs.
      guard isNew || Self.isUnfinished(made.folder, by: asker) else {
        throw HotlineServerShareFailure.exists
      }
      if marking {
        // Again, for one picked up, which starts its week over.
        Self.setUploader(asker.person, on: made.folder.fd)
      }
      return (made.folder, incoming.shownPath, isNew)
    }
  }

  /// Takes the mark off a folder a folder upload made, once everything in it's come, as it's
  /// finished.
  func finished(folder: Open) {
    self.changing.withLock {
      _ = fremovexattr(folder.fd, Self.uploaderName, 0)
    }
  }

  /// Makes the folders `names`, from `folder` down, adding to any there already, but never going
  /// through a link, anything that isn't a folder, or into a folder that was there that Finder
  /// hides, or that's a drop box, for someone who can't see into drop boxes. Gives back the last,
  /// open, and how many it made.
  func makeFolders(_ names: [String], in folder: Open, as asker: Asker) throws -> (folder: Open, made: Int) {
    try self.changing.withLock {
      try self.makeFoldersNow(names, in: folder, as: asker)
    }
  }

  private func makeFoldersNow(_ names: [String], in folder: Open, as asker: Asker) throws -> (folder: Open, made: Int) {
    var current = folder
    var made = 0
    for name in names {
      let isNew = mkdirat(current.fd, name, 0o755) == 0
      if !isNew, errno != EEXIST {
        throw Self.failure(errno)
      }
      if isNew {
        self.index.changed(current.fd)
      }
      guard let next = Open(openat(current.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)) else {
        throw HotlineServerShareFailure.exists
      }
      if isNew {
        made += 1
      } else {
        if Self.isHidden(next) {
          throw HotlineServerShareFailure.notFound
        }
        if !asker.seesDropBoxes, Self.isDropBox(name) {
          throw HotlineServerShareFailure.dropBox
        }
      }
      current = next
    }
    return (current, made)
  }

  /// What a folder upload does about a file in it: passes it by, as it's there already, picks up
  /// the part of it that's there from an upload of theirs that didn't finish, or takes all of it.
  enum Arrival: Sendable, Equatable {
    case there
    case partly(HotlineFileResumeData)
    case new
  }

  /// What a folder upload does about `diskName` in `folder`. Someone else's upload that hasn't
  /// finished, or one being written, is passed by, as one that's there. One no one marked is
  /// taken all over again, as no one can pick it up.
  func arrival(of diskName: String, in folder: Open, as asker: Asker) -> Arrival {
    self.changing.withLock {
      var info = stat()
      if fstatat(folder.fd, diskName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
        return .there
      }
      guard let partial = Self.openPartial(Self.partialName(for: diskName), in: folder.fd, writing: false) else {
        return .new
      }
      guard !Self.isSomeoneElses(partial, asker), flock(partial.fd, LOCK_EX | LOCK_NB) == 0 else {
        return .there
      }
      flock(partial.fd, LOCK_UN)
      return Self.isTheirs(partial, asker) ? .partly(Self.resumeData(of: partial)) : .new
    }
  }

  /// Whether `name` in `dir` is something Finder hides.
  static func isHidden(_ name: String, in dir: Int32) -> Bool {
    guard let opened = Open(openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)) else {
      return false
    }
    return Self.isHidden(opened)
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
      // Past a drop box, someone who can't see in is stopped before anything further is looked
      // for, so what's in it doesn't show by what can be found.
      if names.last.map(Self.isDropBox) == true || linkedIntoDropBox {
        insideDropBox = true
        if !asker.seesDropBoxes {
          throw HotlineServerShareFailure.dropBox
        }
      }
      guard let name = self.match(part, in: current.fd, encoding: asker.encoding, partial: false),
            let opened = self.open(name, in: current.fd), opened.kind == .folder, !Self.isHidden(opened.file) else {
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
    // From what the index keeps, while the folder's as it was read, or from the disk.
    let kept = self.index.folder(dir)
    let names = kept?.names ?? self.names(in: dir)
    for (index, name) in names.enumerated() {
      let shown: String
      if partial {
        guard let final = Self.uploadName(ofPartial: name) else {
          continue
        }
        shown = Self.shownName(final)
      } else if let kept {
        guard let keptShown = kept.shown[index] else {
          continue
        }
        shown = keptShown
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
    let own = openat(dir, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard own >= 0 else {
      return []
    }
    guard let stream = fdopendir(own) else {
      close(own)
      return []
    }
    defer { closedir(stream) }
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

  /// Something in a folder, as it's read without opening it: its name on disk, what it is, its
  /// Finder info's type, creator and flags, its file system's flags, its forks' sizes, how many
  /// things a folder has, and its dates.
  struct Entry: Sendable, Equatable {
    var name: String
    var kind: EntryKind
    var fileID: UInt64 = 0
    var type: UInt32 = 0
    var creator: UInt32 = 0
    var finderFlags: UInt16 = 0
    var flags: UInt32 = 0
    var dataSize: UInt64 = 0
    var resourceSize: UInt64 = 0
    var itemCount: UInt32 = 0
    var created = Date(timeIntervalSince1970: 0)
    var modified = Date(timeIntervalSince1970: 0)
  }

  /// What something in a folder is: a plain file or folder, shown as it is, a symlink, followed
  /// only to somewhere inside, something this Mac's account can't read, which can't be opened, so
  /// isn't shown, as before, or anything else, which never is.
  enum EntryKind: Sendable, Equatable {
    case file, folder, link, unreadable, other
  }

  /// What's in a folder, read many at a time with `getattrlistbulk`, rather than opening each, as
  /// many as `maxRead`, leaving out any whose names aren't UTF-8, as `names(in:)` does. Nil unless
  /// it was all read cleanly, with everything a listing needs, so a disk that can't be read this
  /// way, or leaves anything out, and any error, have it read by opening each thing in it instead,
  /// and never kept.
  func entries(in dir: Int32) -> [Entry]? {
    let own = openat(dir, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard own >= 0 else {
      return nil
    }
    defer { close(own) }
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.commonattr = Self.commonAttributes
    request.dirattr = attrgroup_t(truncatingIfNeeded: ATTR_DIR_ENTRYCOUNT)
    request.fileattr = attrgroup_t(truncatingIfNeeded: ATTR_FILE_DATALENGTH) | attrgroup_t(truncatingIfNeeded: ATTR_FILE_RSRCLENGTH)
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128 * 1024, alignment: 8)
    defer { buffer.deallocate() }
    var entries: [Entry] = []
    reading: while entries.count < Self.maxRead {
      let count = getattrlistbulk(own, &request, buffer.baseAddress, buffer.count, 0)
      if count < 0 {
        return nil
      }
      if count == 0 {
        break
      }
      var start = 0
      for _ in 0..<count {
        guard start + 4 <= buffer.count else {
          return nil
        }
        let length = Int(buffer.loadUnaligned(fromByteOffset: start, as: UInt32.self))
        guard length > 4, start + length <= buffer.count else {
          return nil
        }
        switch Self.entry(in: UnsafeRawBufferPointer(rebasing: buffer[start..<(start + length)])) {
        case .unusable:
          return nil
        case .skipped:
          break
        case .entry(var entry, let accessKnown):
          // Asked, where the disk didn't say whether it can be read, and for every folder, as what
          // the sandbox allows matters too, which the disk doesn't count.
          if entry.kind == .folder || (entry.kind == .file && !accessKnown), faccessat(own, entry.name, R_OK, AT_SYMLINK_NOFOLLOW) != 0 {
            entry.kind = .unreadable
          }
          entries.append(entry)
          if entries.count >= Self.maxRead {
            break reading
          }
        }
        start += length
      }
    }
    return entries
  }

  /// What's asked of each thing in a folder: which of these it has, any error reading it, its name,
  /// what it is, its dates, Finder info and flags, whether this Mac's account can read it, and its
  /// file ID. Each comes back in that order, after its length.
  private static let commonAttributes: attrgroup_t = [
    ATTR_CMN_ERROR, ATTR_CMN_NAME, ATTR_CMN_OBJTYPE, ATTR_CMN_CRTIME, ATTR_CMN_MODTIME, ATTR_CMN_FNDRINFO, ATTR_CMN_FLAGS,
    ATTR_CMN_USERACCESS, ATTR_CMN_FILEID,
  ].reduce(attrgroup_t(truncatingIfNeeded: ATTR_CMN_RETURNED_ATTRS)) { $0 | attrgroup_t(truncatingIfNeeded: $1) }

  /// What a record from `getattrlistbulk` holds.
  enum Record: Equatable {
    /// Something in the folder, with whether the disk said if it can be read.
    case entry(Entry, accessKnown: Bool)
    /// Something left out, as `names(in:)` and opening it would leave it out: its name isn't UTF-8,
    /// or the disk couldn't read it.
    case skipped
    /// A record without all a listing needs, or that runs past its end, so the folder's read by
    /// opening each thing in it instead.
    case unusable
  }

  /// One thing read by `getattrlistbulk`, from its record: its length, which attributes it has,
  /// its error, if there was one, then the rest in the order asked for, each read only within the
  /// record. Anything a listing goes by that the disk leaves out makes it unusable, rather than
  /// taken as nothing, which would show what Finder hides, or a file too big to send.
  static func entry(in record: UnsafeRawBufferPointer) -> Record {
    var offset = 4
    func take<T>(_ type: T.Type) -> T? {
      let size = MemoryLayout<T>.size
      guard offset + size <= record.count else {
        return nil
      }
      defer { offset += size }
      return record.loadUnaligned(fromByteOffset: offset, as: T.self)
    }
    func has(_ attributes: attrgroup_t, _ attribute: some BinaryInteger) -> Bool {
      attributes & attrgroup_t(truncatingIfNeeded: attribute) != 0
    }
    guard let returned = take(attribute_set_t.self) else {
      return .unusable
    }
    let common = returned.commonattr
    if has(common, ATTR_CMN_ERROR) {
      guard let error = take(UInt32.self) else {
        return .unusable
      }
      if error != 0 {
        return .skipped
      }
    }
    let needed = [ATTR_CMN_NAME, ATTR_CMN_OBJTYPE, ATTR_CMN_CRTIME, ATTR_CMN_MODTIME, ATTR_CMN_FNDRINFO, ATTR_CMN_FLAGS, ATTR_CMN_FILEID]
    guard needed.allSatisfy({ has(common, $0) }) else {
      return .unusable
    }
    // The name's where its reference says, from the reference, with its NUL at the end.
    let referenceAt = offset
    guard let reference = take(attrreference_t.self) else {
      return .unusable
    }
    let nameStart = referenceAt + Int(reference.attr_dataoffset)
    let nameEnd = nameStart + Int(reference.attr_length)
    guard nameStart >= offset, nameEnd <= record.count, nameEnd > nameStart else {
      return .unusable
    }
    guard let name = String(validating: record[nameStart..<nameEnd].prefix { $0 != 0 }, as: UTF8.self), !name.isEmpty else {
      return .skipped
    }
    var entry = Entry(name: name, kind: .other)
    guard let type = take(fsobj_type_t.self) else {
      return .unusable
    }
    switch type {
    case VREG.rawValue:
      entry.kind = .file
    case VDIR.rawValue:
      entry.kind = .folder
    case VLNK.rawValue:
      entry.kind = .link
    default:
      entry.kind = .other
    }
    guard let created = take(timespec.self), let modified = take(timespec.self), offset + 32 <= record.count else {
      return .unusable
    }
    entry.created = Self.date(created)
    entry.modified = Self.date(modified)
    let info = Array(record[offset..<(offset + 32)])
    entry.type = info[0..<4].reduce(0) { $0 << 8 | UInt32($1) }
    entry.creator = info[4..<8].reduce(0) { $0 << 8 | UInt32($1) }
    entry.finderFlags = UInt16(info[8]) << 8 | UInt16(info[9])
    offset += 32
    guard let flags = take(UInt32.self) else {
      return .unusable
    }
    entry.flags = flags
    var accessKnown = false
    if has(common, ATTR_CMN_USERACCESS) {
      guard let access = take(UInt32.self) else {
        return .unusable
      }
      accessKnown = true
      // Not opened, as before, when it can't be read.
      if access & UInt32(R_OK) == 0, entry.kind == .file || entry.kind == .folder {
        entry.kind = .unreadable
      }
    }
    guard let id = take(UInt64.self) else {
      return .unusable
    }
    entry.fileID = id
    // A folder's count, and a file's forks' sizes, which a listing shows, and goes by.
    switch entry.kind {
    case .folder:
      guard has(returned.dirattr, ATTR_DIR_ENTRYCOUNT), let count = take(UInt32.self) else {
        return .unusable
      }
      entry.itemCount = count
    case .file:
      guard has(returned.fileattr, ATTR_FILE_DATALENGTH), has(returned.fileattr, ATTR_FILE_RSRCLENGTH),
            let data = take(off_t.self), let resource = take(off_t.self) else {
        return .unusable
      }
      entry.dataSize = UInt64(max(0, data))
      entry.resourceSize = UInt64(max(0, resource))
    case .link, .unreadable, .other:
      break
    }
    return .entry(entry, accessKnown: accessKnown)
  }

  /// What's known about something read without opening it, as `item(_:kind:named:)` has it for
  /// something open. Nil for what isn't shown: an item Finder hides, a Finder alias, or a file too
  /// big to send.
  static func item(_ entry: Entry, kind: Kind) -> Item? {
    // Hidden by Finder, either way it hides things.
    if entry.finderFlags & 0x4000 != 0 || entry.flags & UInt32(UF_HIDDEN) != 0 {
      return nil
    }
    switch kind {
    case .folder:
      return Item(
        name: Self.shownName(entry.name), isFolder: true, type: HotlineServerFileTypes.code("fldr"), creator: 0,
        dataSize: 0, resourceSize: 0, itemCount: entry.itemCount, created: entry.created, modified: entry.modified, isPartial: false
      )
    case .file:
      // A Finder alias, which is no use to anyone elsewhere.
      if entry.finderFlags & 0x8000 != 0 {
        return nil
      }
      guard entry.dataSize <= Self.largestFile, entry.dataSize + entry.resourceSize <= Self.largestFile else {
        return nil
      }
      var type = entry.type
      var creator = entry.creator
      if type == 0 {
        (type, creator) = HotlineServerFileTypes.codes(forName: entry.name)
      }
      return Item(
        name: Self.shownName(entry.name), isFolder: false, type: type, creator: creator,
        dataSize: entry.dataSize, resourceSize: entry.resourceSize, itemCount: 0, created: entry.created, modified: entry.modified, isPartial: false
      )
    }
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
      // Never through a folder Finder hides, as a path to it isn't followed either.
      guard opened.kind == .folder, !Self.isHidden(opened.file) else {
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
    guard let folder = Self.path(of: dir), let real = Self.realPath(target.hasPrefix("/") ? target : folder + "/" + target),
          let root = self.realRoot(), root != "/", real.hasPrefix(root + "/") else {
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
    // Hidden by Finder, either way it hides things.
    if flags & 0x4000 != 0 || info.st_flags & UInt32(UF_HIDDEN) != 0 {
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

  /// Whether something open is hidden by Finder: with its own flag, or its file system's.
  static func isHidden(_ opened: Open) -> Bool {
    var info = stat()
    if fstat(opened.fd, &info) == 0, info.st_flags & UInt32(UF_HIDDEN) != 0 {
      return true
    }
    var finder = [UInt8](repeating: 0, count: 32)
    let size = fgetxattr(opened.fd, "com.apple.FinderInfo", &finder, 32, 0, 0)
    return size >= 10 && (UInt16(finder[8]) << 8 | UInt16(finder[9])) & 0x4000 != 0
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
    // The same string, kept once, for the many names without one.
    name.contains(":") ? name.replacingOccurrences(of: ":", with: "/") : name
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
          !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0 == ":" || Self.turnsTextAround($0) }),
          name.utf8.count <= 255 else {
      return nil
    }
    // Nothing that reads as a path, as some clients join names with "/".
    let parts = name.split(separator: "/", omittingEmptySubsequences: false)
    if parts.count > 1, parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
      return nil
    }
    return name.replacingOccurrences(of: "/", with: ":")
  }

  /// Characters that change which way text runs, which can make a name read as something else,
  /// as "gpj.exe" shown as "exe.jpg".
  static func turnsTextAround(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069:
      true
    default:
      false
    }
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
  /// Which of `names` `part` names, as a client would have it from a list: the same name, in
  /// UTF-8 or as it writes, or, failing that, in lossy Mac OS Roman, as clients send what they
  /// can't spell that way, with "?" for it. For news, as files are matched by `match(_:in:)`.
  static func match(_ part: [UInt8], among names: [String], encoding: HotlineTextEncoding) -> Int? {
    let readings = Self.readings(of: part, encoding: encoding)
    if let exact = names.firstIndex(where: { readings.contains($0) }) {
      return exact
    }
    return names.firstIndex { encoding.bytes($0) == part || HotlineTextEncoding.macOSRoman.bytes($0) == part }
  }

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
  /// Another upload's writing it now.
  case busy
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
