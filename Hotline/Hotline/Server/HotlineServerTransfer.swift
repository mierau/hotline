#if os(macOS)
import Darwin
import Foundation
import NetSocket
import Synchronization

/// A transfer under way, as whatever shows them has it: which way, what, for whom, and how far
/// along it is.
public struct HotlineServerTransfer: Sendable, Equatable, Identifiable {
  public enum Direction: Sendable, Equatable {
    case download
    case upload
  }

  public let id: Int
  public let direction: Direction
  /// What's sent: the path of a file, or of a folder for a folder transfer, from the shared folder,
  /// as names are shown.
  public let path: String
  public let isFolder: Bool
  /// Who it's for.
  public let personID: UInt16
  public let personName: String
  /// How much it is in all, as far as it's known, and how much has gone, in bytes.
  public let size: Int64
  public var done: Int64
  public let started: Date

  public init(id: Int, direction: Direction, path: String, isFolder: Bool, personID: UInt16, personName: String, size: Int64, done: Int64 = 0, started: Date = .now) {
    self.id = id
    self.direction = direction
    self.path = path
    self.isFolder = isFolder
    self.personID = personID
    self.personName = personName
    self.size = size
    self.done = done
    self.started = started
  }
}

/// How fast data can go, shared by everything it's for: no faster than `bytesPerSecond` over
/// time, with up to a quarter second's worth at once. Zero is no limit. Those that go over it wait
/// in turn, each for its share, so together they go no faster than it.
final class HotlineServerRate: Sendable {
  private struct State {
    var bytesPerSecond: Int
    var tokens: Double = 0
    var at = ContinuousClock.now
  }

  private let state: Mutex<State>

  init(bytesPerSecond: Int) {
    self.state = Mutex(State(bytesPerSecond: bytesPerSecond))
  }

  func set(bytesPerSecond: Int) {
    self.state.withLock { $0.bytesPerSecond = bytesPerSecond }
  }

  var bytesPerSecond: Int {
    self.state.withLock { $0.bytesPerSecond }
  }

  /// How much to send or take at a time, going no faster than `rates`: 64 KB, or less, for one
  /// that's slow, so it goes evenly, in pieces that each take no more than a quarter second.
  static func chunkSize(for rates: [HotlineServerRate]) -> Int {
    let slowest = rates.map(\.bytesPerSecond).filter { $0 > 0 }.min() ?? Int.max
    return min(HotlineServerFlattened.chunkSize, max(1_024, slowest / 4))
  }

  /// Waits until `bytes` can go.
  func take(_ bytes: Int) async throws {
    let wait: Double = self.state.withLock { state in
      let now = ContinuousClock.now
      let elapsed = now - state.at
      state.at = now
      guard state.bytesPerSecond > 0 else {
        state.tokens = 0
        return 0
      }
      let rate = Double(state.bytesPerSecond)
      let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
      state.tokens = min(state.tokens + seconds * rate, rate / 4) - Double(bytes)
      return state.tokens >= 0 ? 0 : -state.tokens / rate
    }
    if wait > 0 {
      try await Task.sleep(for: .seconds(min(wait, 3_600)))
    }
  }
}

/// When what a transfer's waiting on, sending or taking in, has to be done by, which the server
/// looks at every second, ending the transfer once it's passed. None while it's waiting its turn
/// to go no faster than it's allowed, which isn't it being stuck.
final class HotlineServerDeadline: Sendable {
  private let deadline = Mutex<ContinuousClock.Instant?>(nil)

  /// Runs `work`, which has to be done within `duration`.
  @discardableResult
  func within<T>(_ duration: Duration, _ work: () async throws -> T) async rethrows -> T {
    self.deadline.withLock { $0 = .now + duration }
    defer { self.deadline.withLock { $0 = nil } }
    return try await work()
  }

  func hasPassed(at now: ContinuousClock.Instant = .now) -> Bool {
    self.deadline.withLock { $0.map { now >= $0 } ?? false }
  }
}

/// How much of a transfer's gone, counted as it goes, for whatever shows it to look at.
final class HotlineServerProgress: Sendable {
  private let bytes = Mutex<Int64>(0)

  func add(_ count: Int) {
    self.bytes.withLock { $0 += Int64(count) }
  }

  var done: Int64 {
    self.bytes.withLock { $0 }
  }
}

// MARK: - Flattened Files

/// Files as transfers send them: flattened, with a header, then an info fork of their type,
/// creator, dates, name and comment, then their data fork, and their resource fork when they have
/// one. And everything about writing one that's coming in.
enum HotlineServerFlattened {
  /// The most of an info fork that's read: a name and comment, and room to spare.
  static let maxInfoSize = 64 * 1024
  /// The most of a resource fork that's taken. Classic resource forks are far smaller.
  static let maxResourceSize: UInt64 = 64 * 1024 * 1024
  /// How much is read or written at a time.
  static let chunkSize = 64 * 1024

  /// What an upload picked up again is told it has, as classic servers say: RFLT, version 1, 34
  /// reserved bytes, then the data fork, and the resource fork when there's some of it.
  static func resumeData(_ resume: HotlineFileResumeData) -> Data {
    var data: [UInt8] = []
    data.append(HotlineServerFileTypes.code("RFLT"), endian: .big)
    data.append(UInt16(1), endian: .big)
    data.append(contentsOf: [UInt8](repeating: 0, count: 34))
    let forks: [(UInt32, UInt32)] = [(HotlineFileForkType.data.rawValue, resume.dataOffset)]
      + (resume.resourceOffset > 0 ? [(HotlineFileForkType.resource.rawValue, resume.resourceOffset)] : [])
    data.append(UInt16(forks.count), endian: .big)
    for (fork, offset) in forks {
      data.append(fork, endian: .big)
      data.append(offset, endian: .big)
      data.append(contentsOf: [UInt8](repeating: 0, count: 8))
    }
    return Data(data)
  }

  /// The info fork for `item`, as a download sends it: AMAC, its codes, no flags, its dates, and
  /// its name and comment, in Mac OS Roman, as classic Macs had them.
  static func info(for item: HotlineServerShare.Item, comment: String) -> Data {
    var data: [UInt8] = []
    data.append(HotlineServerFileTypes.code("AMAC"), endian: .big)
    data.append(item.type, endian: .big)
    data.append(item.creator, endian: .big)
    data.append(UInt32(0), endian: .big)
    data.append(UInt32(0), endian: .big)
    data.append(contentsOf: [UInt8](repeating: 0, count: 32))
    data.append(contentsOf: HotlineServerShare.hotlineDate(item.created))
    data.append(contentsOf: HotlineServerShare.hotlineDate(item.modified))
    data.append(UInt16(0), endian: .big)
    let name = HotlineTextEncoding.macOSRoman.bytes(item.name, limit: 255)
    data.append(UInt16(name.count), endian: .big)
    data.append(contentsOf: name)
    let comment = HotlineTextEncoding.macOSRoman.bytes(comment, limit: 255)
    data.append(UInt16(comment.count), endian: .big)
    data.append(contentsOf: comment)
    return Data(data)
  }

  /// What's sent for a file, from its header on, picking up each fork from where `resume` says.
  struct Plan: Sendable {
    let info: Data
    let dataSize: UInt64
    let resourceSize: UInt64
    let dataOffset: UInt64
    let resourceOffset: UInt64

    init(item: HotlineServerShare.Item, comment: String, resume: HotlineFileResumeData?) {
      self.info = HotlineServerFlattened.info(for: item, comment: comment)
      self.dataSize = item.dataSize
      self.resourceSize = item.resourceSize
      self.dataOffset = min(UInt64(resume?.dataOffset ?? 0), item.dataSize)
      self.resourceOffset = min(UInt64(resume?.resourceOffset ?? 0), item.resourceSize)
    }

    /// Info and data, and resource when there's one.
    var forkCount: UInt16 {
      self.resourceSize > 0 ? 3 : 2
    }

    /// Everything that's sent, headers and all.
    var size: Int64 {
      var size = HotlineFileHeader.DataSize + HotlineFileForkHeader.DataSize + self.info.count + HotlineFileForkHeader.DataSize
      size += Int(self.dataSize - self.dataOffset)
      if self.forkCount == 3 {
        size += HotlineFileForkHeader.DataSize + Int(self.resourceSize - self.resourceOffset)
      }
      return Int64(size)
    }

    /// What comes before the data fork's bytes: the header, the info fork, and the data fork's
    /// header, giving what's left of it.
    var start: Data {
      var start = HotlineFileHeader(forkCount: self.forkCount).data()
      start.append(HotlineFileForkHeader(type: HotlineFileForkType.info.rawValue, dataSize: UInt32(self.info.count)).data())
      start.append(self.info)
      start.append(HotlineFileForkHeader(type: HotlineFileForkType.data.rawValue, dataSize: UInt32(self.dataSize - self.dataOffset)).data())
      return start
    }

    /// The resource fork's header, giving what's left of it.
    var resourceStart: Data {
      HotlineFileForkHeader(type: HotlineFileForkType.resource.rawValue, dataSize: UInt32(self.resourceSize - self.resourceOffset)).data()
    }
  }

  // MARK: Reading

  /// Up to `count` bytes of the data fork of `fd`, from `offset`.
  static func readData(_ fd: Int32, at offset: UInt64, count: Int) throws -> Data {
    var data = Data(count: count)
    let read = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
    guard read >= 0 else {
      throw HotlineServerShareFailure.couldNot(String(cString: strerror(errno)))
    }
    data.count = read
    return data
  }

  /// Up to `count` bytes of the resource fork of `fd`, from `offset`.
  static func readResource(_ fd: Int32, at offset: UInt64, count: Int) throws -> Data {
    var data = Data(count: count)
    let read = data.withUnsafeMutableBytes { fgetxattr(fd, HotlineServerShare.resourceForkName, $0.baseAddress, count, UInt32(clamping: offset), 0) }
    guard read >= 0 else {
      throw HotlineServerShareFailure.couldNot(String(cString: strerror(errno)))
    }
    data.count = read
    return data
  }

  // MARK: Writing

  /// Writes `data` into the data fork of `fd` at `offset`.
  static func writeData(_ data: Data, to fd: Int32, at offset: UInt64) throws {
    var written = 0
    while written < data.count {
      let count = data.withUnsafeBytes { bytes in
        pwrite(fd, bytes.baseAddress! + written, bytes.count - written, off_t(offset) + off_t(written))
      }
      guard count > 0 else {
        throw HotlineServerShareFailure.couldNot(String(cString: strerror(errno)))
      }
      written += count
    }
  }

  /// Writes `data` into the resource fork of `fd` at `offset`.
  static func writeResource(_ data: Data, to fd: Int32, at offset: UInt64) throws {
    let result = data.withUnsafeBytes { fsetxattr(fd, HotlineServerShare.resourceForkName, $0.baseAddress, data.count, UInt32(clamping: offset), 0) }
    guard result == 0 else {
      throw HotlineServerShareFailure.couldNot(String(cString: strerror(errno)))
    }
  }

  /// How much of each fork a file has, which an upload picks up from.
  static func sizes(of fd: Int32) -> (data: UInt64, resource: UInt64) {
    var info = stat()
    let data = fstat(fd, &info) == 0 ? UInt64(max(0, info.st_size)) : 0
    let resource = UInt64(max(0, fgetxattr(fd, HotlineServerShare.resourceForkName, nil, 0, 0, 0)))
    return (data, resource)
  }

  /// Gives a file that's come in what its info fork says: its type and creator, as Finder keeps
  /// them, with no other Finder flags, so nothing's hidden or taken for an alias, its dates, if
  /// they make sense, and its comment. Then it's made readable by everyone and writable by its
  /// owner, and marked as downloaded, as macOS marks what comes from elsewhere, so it's checked
  /// before it's opened.
  static func finish(_ fd: Int32, info: HotlineFileInfoFork?) {
    if let info {
      if info.type != 0 {
        var finder = [UInt8](repeating: 0, count: 32)
        finder.replaceSubrange(0..<4, with: [UInt8](info.type, endian: .big))
        finder.replaceSubrange(4..<8, with: [UInt8](info.creator, endian: .big))
        _ = fsetxattr(fd, "com.apple.FinderInfo", &finder, 32, 0, 0)
      }
      if let comment = info.comment, !comment.isEmpty {
        HotlineServerShare.setComment(String(comment.prefix(HotlineServer.maxCommentLength)), on: fd)
      }
      let sensible = Date(timeIntervalSince1970: -2_082_844_800)...Date.now.addingTimeInterval(86_400)
      if sensible.contains(info.modifiedDate) {
        let seconds = info.modifiedDate.timeIntervalSince1970
        var times = [
          timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
          timespec(tv_sec: Int(seconds.rounded(.down)), tv_nsec: 0),
        ]
        _ = futimens(fd, &times)
      }
      if sensible.contains(info.createdDate) {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        var created = timespec(tv_sec: Int(info.createdDate.timeIntervalSince1970.rounded(.down)), tv_nsec: 0)
        _ = withUnsafeMutableBytes(of: &created) { fsetattrlist(fd, &request, $0.baseAddress, $0.count, 0) }
      }
    }
    fchmod(fd, 0o644)
    let quarantine = String(format: "0081;%08x;Hotline;", Int(Date.now.timeIntervalSince1970))
    _ = quarantine.withCString { fsetxattr(fd, "com.apple.quarantine", $0, strlen($0), 0, 0) }
  }
}
#endif
