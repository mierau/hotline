import Foundation
import Network
import NetSocket

@MainActor
public class HotlineFileUploadClient: @MainActor HotlineTransferClient {
  public struct Configuration: Sendable {
    public var chunkSize: Int = 256 * 1024
    public init() {}
  }

  private let serverAddress: String
  /// The server's port, or its TLS port for a transfer over TLS. The transfer goes to the one after.
  private let serverPort: Int
  /// TLS for the transfer, as the connection it's for has it.
  private let tls: TLSPolicy
  private let referenceNumber: UInt32
  private let fileURL: URL

  private let config: Configuration

  /// What's sent, from where the server has it up to, when it's picking it up
  private let file: HotlineFlattenedFile
  private var transferSize: Int
  /// All of it, what the server has included, which counts as sent
  private let transferTotal: Int
  private var transferProgress: Progress

  private var socket: NetSocket?
  private var uploadTask: Task<Void, Error>?
  /// Stopped, from the transfers list, so however the transfer ends is that, and not a failure.
  private var cancelled = false

  public init?(
    fileURL: URL,
    address: String,
    port: Int,
    tls: TLSPolicy = .disabled,
    reference: UInt32,
    resume: HotlineFileResumeData? = nil,
    configuration: Configuration = .init()
  ) {
    guard let file = try? HotlineFlattenedFile(file: fileURL, resumingFrom: resume) else {
      return nil
    }

    self.serverAddress = address
    self.serverPort = port
    self.tls = tls
    self.referenceNumber = reference
    self.fileURL = fileURL
    self.config = configuration

    self.file = file
    self.transferTotal = file.wholeSize
    self.transferSize = file.alreadySent
    self.transferProgress = Progress(totalUnitCount: Int64(self.transferTotal))
  }

  // MARK: - Public API

  public func upload(
    progress progressHandler: (@Sendable (HotlineTransferProgress) -> Void)? = nil
  ) async throws {
    self.uploadTask?.cancel()

    let task = Task<Void, Error> {
      try await performUpload(progressHandler: progressHandler)
    }
    self.uploadTask = task

    do {
      try await task.value
      self.uploadTask = nil
    } catch {
      self.uploadTask = nil
      if self.cancelled {
        throw CancellationError()
      }
      print("HotlineFileUploadClient[\(self.referenceNumber)]: Failed to upload file: \(error)")
      progressHandler?(.error(error))
      throw error
    }
  }

  /// Cancel the current upload
  public func cancel() {
    self.cancelled = true
    self.uploadTask?.cancel()
    self.uploadTask = nil

    // At once, as a write stuck on a server that's stopped reading only ends when it's cut, and
    // what's left isn't wanted anyway.
    if let socket = self.socket {
      Task {
        await socket.forceClose()
      }
    }
  }

  // MARK: - Implementation

  /// Waits for a server to close the connection, once it's taken what's been sent, but not forever,
  /// for one that waits for the client to close it, or what's sent to it if it says anything.
  private static func serverDone(with socket: NetSocket, within timeout: Duration) async {
    await withTaskGroup(of: Void.self) { group in
      group.addTask {
        _ = try? await socket.read(1)
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
      }
      await group.next()
      group.cancelAll()
    }
  }

  private func updateProgress(sent: Int, speed: Double? = nil, estimate: TimeInterval? = nil) {
    self.transferSize = sent
    self.transferProgress.completedUnitCount = Int64(sent)

    if self.transferProgress.isCancelled {
      self.cancel()
    }
  }

  private func performUpload(
    progressHandler: (@Sendable (HotlineTransferProgress) -> Void)?
  ) async throws {
    let filename = self.fileURL.lastPathComponent

    progressHandler?(.connecting)

    // Start accessing security-scoped resource
    let didStartAccess = fileURL.startAccessingSecurityScopedResource()
    defer {
      if didStartAccess {
        fileURL.stopAccessingSecurityScopedResource()
      }
    }

    // Connect to transfer server
    let socket = try await NetSocket.connect(
      host: self.serverAddress,
      port: HotlinePorts.transferPort(after: self.serverPort),
      tls: self.tls
    )
    defer { Task { await socket.close() } }
    self.socket = socket
    // Stopped while connecting, before there was a connection to close.
    if self.cancelled {
      throw CancellationError()
    }

    // Configure progress for Finder if enabled
    self.transferProgress.fileURL = self.fileURL.resolvingSymlinksInPath()
    self.transferProgress.fileOperationKind = .uploading
    self.transferProgress.publish()
    
    // Connected
    progressHandler?(.connected)

    // Send magic header, with how much is sent
    try await socket.write(Data(endian: .big) {
      "HTXF".fourCharCode()
      self.referenceNumber
      UInt32(self.file.size)
      UInt32.zero
    })

    // What the server has already counts as sent.
    let alreadySent = self.file.alreadySent
    self.updateProgress(sent: alreadySent)
    try await self.file.send(over: socket) { sent, speed in
      let sentNow = alreadySent + sent
      let remaining = self.transferTotal - sentNow
      let estimate: TimeInterval? = if let speed, speed > 0, remaining > 0 {
        TimeInterval(remaining) / speed
      } else {
        nil
      }
      self.updateProgress(sent: sentNow)
      progressHandler?(.transfer(name: filename, size: sentNow, total: self.transferTotal, progress: self.transferProgress.fractionCompleted, speed: speed, estimate: estimate))
    }

    // All of it's been sent, but the server may still be getting it, and writing it, and listing it
    // as empty, until it's done, which it says by closing the connection.
    await Self.serverDone(with: socket, within: .seconds(30))

    self.transferProgress.unpublish()
    progressHandler?(.completed(url: nil))

    print("HotlineFileUploadClient[\(self.referenceNumber)]: Complete!")
  }
}
