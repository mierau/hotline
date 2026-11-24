import Foundation
import NetSocket
import Network
import UniformTypeIdentifiers

protocol HotlineTransferClient {
//  var serverAddress: NWEndpoint.Host { get }
//  var serverPort: NWEndpoint.Port { get }
//  var referenceNumber: UInt32 { get }
//  var status: HotlineTransferStatus { get set }
  
//  func start()
  func cancel()
}

enum HotlineTransferClientError: Error {
  case failedToConnect
  case failedToTransfer
  case cancelled
  /// More than a transfer can say the size of, in its four bytes: 4 GB, less a little for headers.
  case tooLarge
}

enum HotlineFileFork {
  case none
  case info
  case data
  case resource
  case unsupported
}

enum HotlineTransferStatus: Equatable {
  case unconnected
  case connecting
  case connected
  case progress(Double)
  case completing
  case completed
  case failed(HotlineTransferClientError)
}

enum HotlineFileForkType: UInt32 {
  case none = 0
  case unsupported = 1
  case info = 0x494E464F // 'INFO'
  case data = 0x44415441 // 'DATA'
  case resource = 1296122706 // 'MACR'
}

public enum HotlineFolderAction: UInt16 {
  case sendFile = 1
  case resumeFile = 2
  case nextFile = 3
}

struct HotlineFileHeader {
  static let DataSize: Int = 4 + 2 + 16 + 2
  
  let format: UInt32
  let version: UInt16
  let forkCount: UInt16
  
  init?(from data: Data) {
    guard data.count >= HotlineFileHeader.DataSize else {
      return nil
    }
    
    self.format = data.read(UInt32.self, at: 0)!
    self.version = data.read(UInt16.self, at: 4)!
    // 16 bytes of reserved data sits here. Skip it.
    self.forkCount = data.read(UInt16.self, at: 4 + 2 + 16)!
  }
  
  /// The header for a file sent with `forkCount` forks after it
  init(forkCount: UInt16) {
    self.format = "FILP".fourCharCode()
    self.version = 1
    self.forkCount = forkCount
  }

  func data() -> Data {
    Data(endian: .big) {
      self.format
      self.version
      Data(repeating: 0, count: 16)
      self.forkCount
    }
  }
}

// MARK: -

struct HotlineFileForkHeader {
  static let DataSize: Int = 4 + 4 + 4 + 4
  
  let forkType: UInt32
  let compressionType: UInt32
  let dataSize: UInt32
  
  init(type: UInt32, dataSize: UInt32) {
    self.forkType = type
    self.compressionType = 0
    self.dataSize = dataSize
  }
  
  init?(from data: Data) {
    guard data.count >= HotlineFileForkHeader.DataSize else {
      return nil
    }
    
    self.forkType = data.read(UInt32.self, at: 0)!
    self.compressionType = data.read(UInt32.self, at: 4)!
    // 4 bytes of reserved data sits here. Skip it.
    // self.reserved = data.read(UInt32.self, at: 4 + 4)!
    self.dataSize = data.read(UInt32.self, at: 4 + 4 + 4)!
  }
  
  func data() -> Data {
    Data(endian: .big) {
      self.forkType
      self.compressionType
      UInt32.zero
      self.dataSize
    }
  }
  
  var isInfoFork: Bool {
    return self.forkType == HotlineFileForkType.info.rawValue
  }
  
  var isDataFork: Bool {
    return self.forkType == HotlineFileForkType.data.rawValue
  }
  
  var isResourceFork: Bool {
    return self.forkType == HotlineFileForkType.resource.rawValue
  }
}

// MARK: -

/// Where a transfer picks up a file it has part of already: the resume data a server sends to resume
/// an upload, and a client sends to resume a download. It's "RFLT", version 1, 34 reserved bytes and
/// how many forks follow, then for each fork its type, where it starts, and 8 reserved bytes.
public struct HotlineFileResumeData: Equatable, Sendable {
  static let headerSize = 4 + 2 + 34 + 2
  static let forkSize = 4 + 4 + 4 + 4

  /// How much of the data fork there is already
  public var dataOffset: UInt32
  /// How much of the resource fork there is already
  public var resourceOffset: UInt32

  public init(dataOffset: UInt32, resourceOffset: UInt32 = 0) {
    self.dataOffset = dataOffset
    self.resourceOffset = resourceOffset
  }

  /// Reads it as a server sends it. A fork it leaves out starts from the beginning, as Mobius lists
  /// only the data fork. It's read as far as there are forks, rather than as far as it says there
  /// are, since 1.9's Windows server says two and sends one.
  public init?<Bytes: RandomAccessCollection>(from data: Bytes) where Bytes.Element == UInt8 {
    guard data.count >= Self.headerSize,
          data.read(UInt32.self, at: 0) == "RFLT".fourCharCode(),
          let count = data.read(UInt16.self, at: Self.headerSize - 2)
    else {
      return nil
    }
    self.init(dataOffset: 0)
    var offset = Self.headerSize
    for _ in 0..<count {
      guard let fork = data.read(UInt32.self, at: offset),
            let start = data.read(UInt32.self, at: offset + 4)
      else {
        break
      }
      switch fork {
      case HotlineFileForkType.data.rawValue:
        self.dataOffset = start
      case HotlineFileForkType.resource.rawValue:
        self.resourceOffset = start
      default:
        break
      }
      offset += Self.forkSize
    }
  }

  /// As a client sends it to resume a download, with both forks
  public func data() -> Data {
    Data(endian: .big) {
      "RFLT".fourCharCode()
      UInt16(1)
      Data(repeating: 0, count: 34)
      UInt16(2)
      HotlineFileForkType.data.rawValue
      self.dataOffset
      UInt32.zero
      UInt32.zero
      HotlineFileForkType.resource.rawValue
      self.resourceOffset
      UInt32.zero
      UInt32.zero
    }
  }
}

// MARK: -

/// A file as an upload sends it: a flattened file object of its info fork, its data fork and, when
/// it has one, its resource fork, each from where the server already has it up to, when the upload
/// picks up one that didn't finish.
///
/// The data fork goes even when it's empty, as servers read one after the info fork, whatever the
/// header says, and the resource fork only when there's one, as servers read a third fork when
/// there are three.
struct HotlineFlattenedFile {
  let url: URL
  /// Its info fork: type and creator codes, dates, name and comment
  let info: Data
  let dataForkSize: UInt32
  let resourceForkSize: UInt32
  /// Where each fork starts, past what the server has already
  let dataOffset: UInt32
  let resourceOffset: UInt32

  /// - Throws: `HotlineTransferClientError.tooLarge` for one too big for its size to fit in the
  ///   four bytes transfers say it in, or why it couldn't be read.
  init(file url: URL, resumingFrom resume: HotlineFileResumeData? = nil) throws {
    guard let info = HotlineFileInfoFork(file: url)?.data() else {
      throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: url])
    }
    let sizes = try FileManager.default.getFileForkSizes(url)
    self.url = url
    self.info = info
    self.dataForkSize = sizes.dataForkSize
    self.resourceForkSize = sizes.resourceForkSize
    self.dataOffset = min(resume?.dataOffset ?? 0, sizes.dataForkSize)
    self.resourceOffset = min(resume?.resourceOffset ?? 0, sizes.resourceForkSize)
    guard self.wholeSize <= Int(UInt32.max) else {
      throw HotlineTransferClientError.tooLarge
    }
  }

  /// Info and data, and resource when there's one
  var forkCount: UInt16 {
    self.resourceForkSize > 0 ? 3 : 2
  }

  /// How much of the data fork is sent
  var dataToSend: UInt32 {
    self.dataForkSize - self.dataOffset
  }

  /// How much of the resource fork is sent
  var resourceToSend: UInt32 {
    self.resourceForkSize - self.resourceOffset
  }

  /// What's sent, headers and all, and what an upload says it's sending
  var size: Int {
    self.wholeSize - self.alreadySent
  }

  /// What would be sent from the start
  var wholeSize: Int {
    var size = HotlineFileHeader.DataSize + HotlineFileForkHeader.DataSize + self.info.count + HotlineFileForkHeader.DataSize + Int(self.dataForkSize)
    if self.forkCount == 3 {
      size += HotlineFileForkHeader.DataSize + Int(self.resourceForkSize)
    }
    return size
  }

  /// What the server has already, which counts as sent
  var alreadySent: Int {
    Int(self.dataOffset) + Int(self.resourceOffset)
  }

  /// Sends it, from its header on, telling `progress` how much of it has gone, and how fast it's
  /// going, as more does.
  func send(over socket: NetSocket, progress: (_ sent: Int, _ bytesPerSecond: Double?) -> Void) async throws {
    let start = Data(endian: .big) {
      HotlineFileHeader(forkCount: self.forkCount).data()
      HotlineFileForkHeader(type: HotlineFileForkType.info.rawValue, dataSize: UInt32(self.info.count)).data()
      self.info
      HotlineFileForkHeader(type: HotlineFileForkType.data.rawValue, dataSize: self.dataToSend).data()
    }
    try await socket.write(start)
    var sent = start.count
    progress(sent, nil)

    if self.dataToSend > 0 {
      try await Self.send(self.url, from: self.dataOffset, length: self.dataToSend, over: socket) { forkSent, speed in
        progress(sent + forkSent, speed)
      }
      sent += Int(self.dataToSend)
    }

    guard self.forkCount == 3 else {
      return
    }
    try await socket.write(HotlineFileForkHeader(type: HotlineFileForkType.resource.rawValue, dataSize: self.resourceToSend).data())
    sent += HotlineFileForkHeader.DataSize
    progress(sent, nil)
    if self.resourceToSend > 0 {
      try await Self.send(self.url.urlForResourceFork(), from: self.resourceOffset, length: self.resourceToSend, over: socket) { forkSent, speed in
        progress(sent + forkSent, speed)
      }
    }
  }

  /// Sends `length` bytes of the fork at `url`, starting `offset` bytes in.
  private static func send(_ url: URL, from offset: UInt32, length: UInt32, over socket: NetSocket, progress: (_ sent: Int, _ bytesPerSecond: Double?) -> Void) async throws {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    for try await update in await socket.writeFile(from: handle, length: Int(length)) {
      progress(update.sent, update.bytesPerSecond)
    }
  }
}

// MARK: -

struct HotlineFileInfoFork {
  static let BaseDataSize: Int = 4 + 4 + 4 + 4 + 4 + 32 + 8 + 8 + 2 + 2
  
  let platform: UInt32
  let type: UInt32
  let creator: UInt32
  let flags: UInt32
  let platformFlags: UInt32
  let createdDate: Date
  let modifiedDate: Date
  let nameScript: UInt16
  let name: String
  let comment: String?
  var headerSize: Int
  
  init?(file fileURL: URL) {
    guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else {
      return nil
    }
    
    self.platform = "AMAC".fourCharCode()

    if let hfsInfo = try? FileManager.default.getHFSTypeAndCreator(fileURL) {
      self.type = hfsInfo.hfsType
      self.creator = hfsInfo.hfsCreator
    }
    else {
      self.type = 0
      self.creator = 0
    }

    self.flags = 0
    self.platformFlags = 0

    let dateInfo = FileManager.default.getCreatedAndModifiedDates(fileURL)
    self.createdDate = dateInfo.createdDate
    self.modifiedDate = dateInfo.modifiedDate

    self.nameScript = 0
    self.name = fileURL.lastPathComponent

    let fileComment = try? FileManager.default.getFinderComment(fileURL)
    self.comment = fileComment ?? ""

    self.headerSize = 0
  }

  init?(from data: Data) {
    // Make sure we have at least enough data to read basic header data
    guard data.count >= HotlineFileInfoFork.BaseDataSize else {
      return nil
    }
    
    if
      let platform = data.read(UInt32.self, at: 0),
      let type = data.read(UInt32.self, at: 4),
      let creator = data.read(UInt32.self, at: 4 + 4),
      let flags = data.read(UInt32.self, at: 4 + 4 + 4),
      let platformFlags = data.read(UInt32.self, at: 4 + 4 + 4 + 4),
      // 32 bytes of reserved data sits here. Skip it.
      let nameScript = data.read(UInt16.self, at: 4 + 4 + 4 + 4 + 4 + 32 + 8 + 8) {
      
      let createdDate = data.readDate(at: 4 + 4 + 4 + 4 + 4 + 32) ?? Date.now
      let modifiedDate = data.readDate(at: 4 + 4 + 4 + 4 + 4 + 32 + 8) ?? Date.now
      
      let (n, nl) = data.readLongPString(at: 4 + 4 + 4 + 4 + 4 + 32 + 8 + 8 + 2)
      if let name = n {
        self.platform = platform
        self.type = type
        self.creator = creator
        self.flags = flags
        self.platformFlags = platformFlags
        self.createdDate = createdDate
        self.modifiedDate = modifiedDate
        self.nameScript = nameScript
        self.name = name
        
        var calculatedHeaderSize: Int = HotlineFileInfoFork.BaseDataSize + nl
        var commentRead: String? = nil
        if data.count >= HotlineFileInfoFork.BaseDataSize + nl + 2 {
          let commentLength = data.read(UInt16.self, at: HotlineFileInfoFork.BaseDataSize + nl)!
          var commentCorrupted = false
          
          // Some servers have incorrect data length for the INFO fork
          // the length they send is what it should be but don't include
          // the comment length in the actual data, so we end up with mismatched
          // lengths. So here we test if the length we read is actually 'DA'
          // or the first part of the "DATA" fork header.
          // Needless to say, stuff like this makes for sad code but this ain't so bad.
          if commentLength == 0x4441 {
            commentCorrupted = true
          }
          
          if !commentCorrupted {
            let (c, cl) = data.readLongPString(at: HotlineFileInfoFork.BaseDataSize + nl)
            calculatedHeaderSize += 2
            if cl > 0 {
              calculatedHeaderSize += Int(cl)
              if let ct = c, cl > 0 {
                commentRead = ct
              }
            }
          }
        }
        
        self.comment = commentRead
        self.headerSize = calculatedHeaderSize
        return
      }
    }
    
    return nil
  }
  
  func data() -> Data? {
    guard let fileName = self.name.data(using: .macOSRoman, allowLossyConversion: true) else {
      return nil
    }
    
    let data = Data(endian: .big) {
      self.platform
      self.type
      self.creator
      self.flags
      self.platformFlags
      Data(repeating: 0, count: 32)
      self.createdDate
      self.modifiedDate
      self.nameScript
      UInt16(fileName.count)
      fileName
      // Lossy, rather than leaving out its length, which servers read, and no longer than that says.
      if let commentData = self.comment?.data(using: .macOSRoman, allowLossyConversion: true)?.prefix(Int(UInt16.max)) {
        UInt16(commentData.count)
        commentData
      }
    }
    
    return data
  }
}
