#if os(macOS)
import Darwin
import Foundation
import Synchronization

/// What's been read of a shared folder, a folder at a time, kept so that listing a folder again,
/// or finding a name in it, reads nothing from the disk until it changes.
///
/// Each folder's kept by its device and inode, so one that's moved or renamed is still known, with
/// when it was made, so one that's come to have another's inode isn't taken for it, and when its
/// inode last changed, as the disk said just before it was read. Every use checks that against the
/// folder as it is now, so anything added, removed or renamed in it, by anyone, is read again at
/// once. What the disk doesn't count as a change to the folder, like a file in it growing, or a
/// folder in it having more in it, marks it: from the server, as it makes the change, and from the
/// file system's events, while they're watched. Unwatched, a folder's kept for `unwatchedFor`.
///
/// It holds what someone who can see everything would be shown. Who's shown what, and what can be
/// reached, is still worked out for each request, as before: drop boxes, hidden items and links.
final class HotlineServerShareIndex: Sendable {
  /// A folder, as the disk knows it.
  struct Key: Hashable, Sendable {
    let device: Int32
    let inode: UInt64
  }

  /// A folder as it is now: its key, when it was made, and when its inode last changed, which
  /// anything added to it, taken from it or renamed in it changes.
  struct Identity: Sendable, Equatable {
    let key: Key
    let born: Int
    let changed: Int
  }

  /// A folder as it was read.
  struct Folder: Sendable {
    let born: Int
    let changed: Int
    /// Every name in it, as `HotlineServerShare.names(in:)` reads them, and each as it's shown, or
    /// nil for one that isn't, for finding what a client names.
    let names: [String]
    let shown: [String?]
    /// What its listing has, or nil when it's read for each listing, as while uploads are going
    /// into it.
    let contents: HotlineServerShare.Contents?
    /// The folders in it, by their keys, and the names of those shown, for reading what's in them.
    let children: [Key]
    let subfolders: [String]
    /// When it's no longer kept, while changes to it aren't watched.
    let until: ContinuousClock.Instant?
    var used: UInt64 = 0
  }

  private struct State {
    var folders: [Key: Folder] = [:]
    /// What each kept folder's in, for marking it too.
    var parents: [Key: Key] = [:]
    /// How much is kept, against `cap`: each folder's names, and the folder.
    var size = 0
    var clock: UInt64 = 0
    /// Folders being read now, how many times over, and whether they were marked meanwhile, so
    /// what's read before a change isn't kept after it.
    var reading: [Key: (count: Int, marked: Bool)] = [:]
    var watching = false
    var cap: Int
    var unwatchedFor: Duration
    /// How many times a folder's been read and kept, for tests.
    var reads = 0
  }

  private let state: Mutex<State>

  /// The most names, and folders, kept at once, about 30 MB of them. Past that, those used least
  /// lately go.
  static let defaultCap = 200_000

  init(cap: Int = HotlineServerShareIndex.defaultCap, unwatchedFor: Duration = .seconds(10)) {
    self.state = Mutex(State(cap: cap, unwatchedFor: unwatchedFor))
  }

  /// What the folder open as `fd` is now, or nil when it can't be told, or isn't a folder.
  static func identity(of fd: Int32) -> Identity? {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
      return nil
    }
    return Identity(
      key: Key(device: info.st_dev, inode: info.st_ino),
      born: Self.nanoseconds(info.st_birthtimespec), changed: Self.nanoseconds(info.st_ctimespec)
    )
  }

  static func nanoseconds(_ time: timespec) -> Int {
    time.tv_sec &* 1_000_000_000 &+ time.tv_nsec
  }

  // MARK: - Looking

  /// What's kept of the folder open as `fd`, while it's as it was read, and nothing's marked it.
  func folder(_ fd: Int32) -> Folder? {
    guard let identity = Self.identity(of: fd) else {
      return nil
    }
    let now = ContinuousClock.now
    return self.state.withLock { state in
      guard var folder = state.folders[identity.key] else {
        return nil
      }
      guard folder.born == identity.born, folder.changed == identity.changed, folder.until.map({ now < $0 }) ?? true else {
        Self.drop(identity.key, from: &state)
        return nil
      }
      state.clock &+= 1
      folder.used = state.clock
      state.folders[identity.key] = folder
      return folder
    }
  }

  /// Notes that the folder open as `fd` is about to be read, and gives back what it is now, to keep
  /// what's read as. Each is followed by `keep` or `didntKeep`.
  func willRead(_ fd: Int32) -> Identity? {
    guard let identity = Self.identity(of: fd) else {
      return nil
    }
    self.state.withLock { state in
      var reading = state.reading[identity.key] ?? (0, false)
      reading.count += 1
      state.reading[identity.key] = reading
    }
    return identity
  }

  /// Keeps what was read of a folder, as it was when `willRead` said, with the inodes of the
  /// folders in it, and the names of those shown, unless it was marked while it was read, or it has
  /// more names than are kept in all. One on a disk that isn't this Mac's own is kept for
  /// `unwatchedFor` even while changes are watched, as they aren't heard of from there.
  func keep(_ identity: Identity, names: [String], contents: HotlineServerShare.Contents?, folders: [UInt64], subfolders: [String], isLocal: Bool) {
    let shown = names.map { HotlineServerShare.isShown($0) ? HotlineServerShare.shownName($0) : nil }
    let now = ContinuousClock.now
    self.state.withLock { state in
      guard Self.doneReading(identity.key, in: &state), Self.cost(of: names) <= state.cap else {
        return
      }
      Self.drop(identity.key, from: &state)
      let children = folders.map { Key(device: identity.key.device, inode: $0) }
      state.clock &+= 1
      state.folders[identity.key] = Folder(
        born: identity.born, changed: identity.changed, names: names, shown: shown, contents: contents, children: children,
        subfolders: subfolders, until: state.watching && isLocal ? nil : now + state.unwatchedFor, used: state.clock
      )
      state.size += Self.cost(of: names)
      for child in children {
        state.parents[child] = identity.key
      }
      state.reads += 1
      Self.makeRoom(in: &state, keeping: identity.key)
    }
  }

  /// Notes that what was read of a folder isn't to be kept, as reading it failed.
  func didntKeep(_ identity: Identity) {
    self.state.withLock { state in
      _ = Self.doneReading(identity.key, in: &state)
    }
  }

  /// What a folder counts for against the cap: its names, and itself, so even empty folders do.
  private static func cost(of names: [String]) -> Int {
    names.count + 1
  }

  /// Counts a read of `key` done, saying whether it can be kept: whether nothing marked it while
  /// it was read.
  private static func doneReading(_ key: Key, in state: inout State) -> Bool {
    guard var reading = state.reading[key] else {
      return true
    }
    reading.count -= 1
    state.reading[key] = reading.count > 0 ? reading : nil
    return !reading.marked
  }

  // MARK: - Changes

  /// Marks the folder open as `fd` as changed, and the one it's in, whose listing says how much is
  /// in it, and when it last changed.
  func changed(_ fd: Int32) {
    guard let identity = Self.identity(of: fd) else {
      return
    }
    self.changed(identity.key)
  }

  /// The same, by its key.
  func changed(_ key: Key) {
    self.state.withLock { state in
      let parent = state.parents[key]
      Self.mark(key, in: &state)
      if let parent {
        Self.mark(parent, in: &state)
      }
    }
  }

  /// Marks every folder as changed, as when the file system's lost track of what did.
  func changedAll() {
    self.state.withLock { state in
      for key in Array(state.folders.keys) {
        Self.drop(key, from: &state)
      }
      for key in Array(state.reading.keys) {
        state.reading[key]?.marked = true
      }
    }
  }

  /// A marked folder's read again when it's next wanted, and isn't kept until then, and one being
  /// read now isn't kept as it's read.
  private static func mark(_ key: Key, in state: inout State) {
    Self.drop(key, from: &state)
    if state.reading[key] != nil {
      state.reading[key]?.marked = true
    }
  }

  /// Forgets a folder, and what's known of what the folders in it are in.
  private static func drop(_ key: Key, from state: inout State) {
    guard let folder = state.folders.removeValue(forKey: key) else {
      return
    }
    state.size -= Self.cost(of: folder.names)
    for child in folder.children where state.parents[child] == key {
      state.parents[child] = nil
    }
  }

  /// Forgets those used least lately, a tenth of what's kept at a time, while more than `cap`
  /// names are, but never the one just kept.
  private static func makeRoom(in state: inout State, keeping kept: Key) {
    guard state.size > state.cap else {
      return
    }
    let enough = state.cap - state.cap / 10
    for (key, _) in state.folders.sorted(by: { $0.value.used < $1.value.used }) where key != kept {
      guard state.size > enough else {
        break
      }
      Self.drop(key, from: &state)
    }
  }

  // MARK: - Watching

  /// Whether changes are watched, so what's kept is kept until something changes, rather than for
  /// `unwatchedFor`. Either way, what's kept now is forgotten, as it was kept the other way.
  var isWatching: Bool {
    get {
      self.state.withLock { $0.watching }
    }
    set {
      self.state.withLock { state in
        state.watching = newValue
        for key in Array(state.folders.keys) {
          Self.drop(key, from: &state)
        }
        // Nor is anything being read now, which started before.
        for key in Array(state.reading.keys) {
          state.reading[key]?.marked = true
        }
      }
    }
  }

  /// Whether there's room for more, short of the cap, for reading ahead.
  var hasRoom: Bool {
    self.state.withLock { $0.size < $0.cap - $0.cap / 10 }
  }

  // MARK: - For Tests

  /// How many times a folder's been read and kept, and how many names are kept.
  var reads: Int {
    self.state.withLock { $0.reads }
  }

  var size: Int {
    self.state.withLock { $0.size }
  }

  func setCap(_ cap: Int) {
    self.state.withLock { $0.cap = cap }
  }

  func setUnwatchedFor(_ duration: Duration) {
    self.state.withLock { $0.unwatchedFor = duration }
  }
}

/// Watches a shared folder with the file system's events, while it's shared, marking each folder
/// that changes in the index, so it's read again when it's next wanted, and reads every folder into
/// the index in the background as it starts, so even the first time a folder's opened is quick.
///
/// Only a folder on this Mac's own disks is watched, as the file system doesn't hear of changes
/// made to a network volume from other computers. One that isn't keeps what's read of it for a
/// moment, as listings always were.
final class HotlineServerShareWatcher: @unchecked Sendable {
  // `stream` is only touched on `queue`, which the stream calls back on too.
  private let queue = DispatchQueue(label: "Hotline Server Share Watching", qos: .utility)
  private let scanning = DispatchQueue(label: "Hotline Server Share Reading", qos: .utility)
  private let queueKey = DispatchSpecificKey<Bool>()
  private var stream: FSEventStreamRef?
  /// Counted up each time it starts or stops, so a scan from before stops.
  private let generation = Atomic<Int>(0)
  /// The shared folder, open, which it follows as it's moved, and what's kept of it.
  private let root: Int32
  private let index: HotlineServerShareIndex
  /// How long the file system gathers changes for, after the first, before saying.
  static let latency: CFTimeInterval = 1

  init(root: Int32, index: HotlineServerShareIndex) {
    self.root = root
    self.index = index
    self.queue.setSpecific(key: self.queueKey, value: true)
  }

  /// Whether it's watching now.
  var isWatching: Bool {
    self.onQueue { self.stream != nil }
  }

  /// Starts watching, unless it is already, or the folder isn't on this Mac's own disks, and reads
  /// what's in `share` into the index from the top down, in the background.
  func start(_ share: HotlineServerShare) {
    let generation: Int? = self.onQueue {
      guard self.stream == nil, Self.isLocal(self.root), self.startStream() else {
        return nil
      }
      self.index.isWatching = true
      return self.generation.add(1, ordering: .relaxed).newValue
    }
    guard let generation else {
      return
    }
    self.scanning.async { [weak share, weak self] in
      share?.readAhead(while: { self?.generation.load(ordering: .relaxed) == generation })
    }
  }

  /// Stops watching, and forgets what's kept, as it would no longer be kept up to date.
  func stop() {
    self.onQueue {
      self.generation.add(1, ordering: .relaxed)
      guard self.stream != nil else {
        return
      }
      self.stopStream()
      self.index.isWatching = false
    }
  }

  /// Runs `work` on `queue`, waiting for it, or at once when that's where this is.
  private func onQueue<T>(_ work: () -> T) -> T {
    DispatchQueue.getSpecific(key: self.queueKey) == true ? work() : self.queue.sync(execute: work)
  }

  /// Whether the folder open as `fd` is on one of this Mac's own disks.
  static func isLocal(_ fd: Int32) -> Bool {
    var info = statfs()
    return fstatfs(fd, &info) == 0 && info.f_flags & UInt32(MNT_LOCAL) != 0
  }

  // MARK: - The Stream

  /// Starts the stream on where the folder is now, with every symlink on the way followed, as the
  /// file system names what changed, or says it couldn't.
  private func startStream() -> Bool {
    guard let path = HotlineServerShare.path(of: self.root).flatMap(HotlineServerShare.realPath) else {
      return false
    }
    var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
    let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
    guard let stream = FSEventStreamCreate(
      kCFAllocatorDefault, Self.callback, &context, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), Self.latency, flags
    ) else {
      return false
    }
    FSEventStreamSetDispatchQueue(stream, self.queue)
    guard FSEventStreamStart(stream) else {
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
      return false
    }
    self.stream = stream
    return true
  }

  private func stopStream() {
    guard let stream = self.stream else {
      return
    }
    FSEventStreamStop(stream)
    FSEventStreamInvalidate(stream)
    FSEventStreamRelease(stream)
    self.stream = nil
  }

  private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
    guard let info else {
      return
    }
    let watcher = Unmanaged<HotlineServerShareWatcher>.fromOpaque(info).takeUnretainedValue()
    let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
    watcher.changed(paths, Array(UnsafeBufferPointer(start: flags, count: count)))
  }

  /// What the file system says changed, on `queue`: each folder named, and what it's in, and
  /// everything, when it's lost track, or the folder itself has moved, which the stream then
  /// follows, once this call's done, as a stream isn't stopped from inside its own callback.
  private func changed(_ paths: [String], _ flags: [FSEventStreamEventFlags]) {
    let lost = FSEventStreamEventFlags(
      kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
        | kFSEventStreamEventFlagUnmount
    )
    let moved = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
    var everything = false
    var followed = false
    for (path, flag) in zip(paths, flags) {
      if flag & moved != 0 {
        followed = true
      } else if flag & lost != 0 {
        everything = true
      } else {
        self.marked(path)
      }
    }
    if followed {
      self.queue.async {
        self.follow()
      }
    }
    if everything || followed {
      self.index.changedAll()
    }
  }

  /// Starts the stream again on where the folder is now, after it's moved, unless it's been
  /// stopped meanwhile. If it can't, what's read is kept for a moment, as if it weren't watched.
  private func follow() {
    guard self.stream != nil else {
      return
    }
    self.stopStream()
    if !self.startStream() {
      self.index.isWatching = false
    }
    self.index.changedAll()
  }

  /// Marks the folder at `path`, and what it's in. One that isn't there by that path anymore may
  /// be somewhere else now, as a folder it was in was renamed, so everything is.
  private func marked(_ path: String) {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
      self.index.changedAll()
      return
    }
    self.index.changed(HotlineServerShareIndex.Key(device: info.st_dev, inode: info.st_ino))
  }
}
#endif
