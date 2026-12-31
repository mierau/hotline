import SwiftUI
import UserNotifications
import NetSocket

// MARK: - Files & Transfers

extension HotlineState {

  /// Says how a transfer went, titled with the server it's from, like the server's others.
  private func postTransferNotification(_ body: String, transfer: TransferInfo) {
    #if os(macOS)
    guard Prefs.shared.showTransferNotifications else { return }

    let content = UNMutableNotificationContent()
    content.title = transfer.serverName ?? ""
    content.body = body
    content.sound = .default
    content.userInfo = ["type": "transfer"]

    let request = UNNotificationRequest(
      identifier: "transfer-\(transfer.id)",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(request)
    #endif
  }

  @discardableResult
  func getFileList(path: [String] = [], suppressErrors: Bool = false, preferCache: Bool = false) async throws -> [FileInfo]? {
    guard let client = self.client else {
      throw HotlineClientError.notConnected
    }

    // Check cache first if preferred
    if preferCache, let cached = self.cachedFileList(for: path, ttl: self.fileSearchConfig.cacheTTL, allowStale: false) {
      return cached.items
    }

    // Shown on its row as being listed, while it is.
    let folder = path.isEmpty ? nil : self.findFile(in: self.files, at: path)
    folder?.listings += 1
    defer {
      folder?.listings -= 1
    }

    let hotlineFiles: [HotlineFile]
    do {
      hotlineFiles = try await client.getFileList(path: path)
    }
    catch let error as HotlineClientError {
      // Not for the folders a search goes through, some of which, like drop boxes, can't be
      // opened, and which it goes on without.
      if !suppressErrors {
        self.displayError(error, message: error.userMessage)
      }
      self.filesLoaded = true
      return nil
    }

    var newFiles = hotlineFiles.map { FileInfo(hotlineFile: $0) }

    // Update UI state
    if path.isEmpty {
      self.filesLoaded = true
      // Preserve existing folder nodes, and what's known of their children, so that deep-linked
      // folders loaded via ensureIntermediateFolders aren't destroyed when the root listing is
      // (re-)fetched.
      newFiles = Self.merged(newFiles, into: self.files)
      self.files = newFiles
    } else {
      // Ensure intermediate folder nodes exist so we can attach children
      self.ensureIntermediateFolders(for: path)

      // Update parent's children
      let parentFile = self.findFile(in: self.files, at: path)
      newFiles = Self.merged(newFiles, into: parentFile?.children)
      parentFile?.children = newFiles
      parentFile?.loaded = true
      // Expanded search hits live outside the browser tree.
      if let hit = self.fileSearchResults.first(where: { $0.searchParent != nil && $0.path == path }) {
        hit.children = newFiles
        hit.loaded = true
      }
    }

    // Cache the result
    self.storeFileListInCache(newFiles, for: path)

    return newFiles
  }

  /// Lists folders again, as asked for, as the server has them now, each once, one after another, as
  /// gently on the server as it can be, and not one that's being listed again already, with what
  /// hasn't changed in each kept as it was.
  @MainActor
  func refreshFileLists(_ paths: [[String]]) async {
    var seen: Set<[String]> = []
    for path in paths where seen.insert(path).inserted && !self.refreshingFileLists.contains(path) {
      self.refreshingFileLists.insert(path)
      self.invalidateFileListCache(for: path)
      let _ = try? await self.getFileList(path: path)
      self.refreshingFileLists.remove(path)
    }
  }

  /// A folder's listing, with what hasn't changed since it was last listed kept as it was, so it's
  /// shown, selected and open as it was, rather than all of it shown anew, and only what's changed
  /// is new, though a folder that's changed keeps what's known of what's in it, and whether it's
  /// open.
  private static func merged(_ listed: [FileInfo], into existing: [FileInfo]?) -> [FileInfo] {
    guard let existing, !existing.isEmpty else {
      return listed
    }
    let byName = Dictionary(existing.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    return listed.map { file in
      guard let old = byName[file.name], old.isFolder == file.isFolder else {
        return file
      }
      if old.type == file.type, old.creator == file.creator, old.fileSize == file.fileSize, old.isUnavailable == file.isUnavailable {
        return old
      }
      if file.isFolder {
        file.children = old.children
        file.loaded = old.loaded
        file.expanded = old.expanded
      }
      return file
    }
  }

  func getFileDetails(_ fileName: String, path: [String]) async throws -> FileDetails? {
    guard let client = self.client else {
      throw HotlineClientError.notConnected
    }

    var fullPath: [String] = []
    if path.count > 1 {
      fullPath = Array(path[0..<path.count-1])
    }

    return try await client.getFileInfo(name: fileName, path: fullPath)
  }

  @discardableResult
  func setFileInfo(fileName: String, path filePath: [String], fileNewName: String?, comment: String?) async throws -> Bool {
    guard let client = self.client else {
      throw HotlineClientError.notConnected
    }

    do {
      try await client.setFileInfo(name: fileName, path: filePath, newName: fileNewName, comment: comment)
      self.invalidateFileListCache(for: filePath, includingAncestors: true)
      if fileNewName != nil, self.client === client { self.refreshServerSearch() }
      return true
    }
    catch let error as HotlineClientError {
      self.displayError(error, message: error.userMessage)
    }

    return false
  }

  @discardableResult
  func newFolder(name: String, parentPath: [String]) async throws -> Bool {
    guard let client = self.client else {
      throw HotlineClientError.notConnected
    }

    do {
      try await client.newFolder(name: name, path: parentPath)
      self.invalidateFileListCache(for: parentPath, includingAncestors: true)
      if self.client === client { self.refreshServerSearch() }
      return true
    }
    catch let error as HotlineClientError {
      self.displayError(error, message: error.userMessage)
    }

    return false
  }

  @discardableResult
  @MainActor
  func deleteFile(_ fileName: String, path: [String]) async throws -> Bool {
    guard let client = self.client else {
      throw HotlineClientError.notConnected
    }

    var fullPath: [String] = []
    if path.count > 1 {
      fullPath = Array(path[0..<path.count-1])
    }

    do {
      try await client.deleteFile(name: fileName, path: fullPath)
      self.invalidateFileListCache(for: fullPath, includingAncestors: true)
      return true
    }
    catch let error as HotlineClientError {
      self.displayError(error, message: error.userMessage)
    }

    return false
  }

  /// Download a file from the server.
  ///
  /// - Parameters:
  ///   - fileName: Name of the file to download
  ///   - path: Path components to the file (includes the filename as last component)
  ///   - destination: Optional destination URL. If nil, downloads to Downloads folder.
  ///   - progressCallback: Optional callback for progress updates (receives TransferInfo and progress 0.0-1.0)
  ///   - callback: Optional completion callback (receives TransferInfo and final file URL)
  ///   - transfer: How it's been shown, waiting its turn, if it has, to start, rather than a new one
  ///   - failureCallback: Optional callback for when it doesn't download, once, with why
  @MainActor
  func downloadFile(_ fileName: String, path: [String], to destination: URL? = nil, transfer queued: TransferInfo? = nil, progress progressCallback: ((TransferInfo) -> Void)? = nil, complete callback: ((TransferInfo) -> Void)? = nil, failed failureCallback: ((Error) -> Void)? = nil) {
    // Shown failed, if it was shown waiting, and why, once.
    func fail(_ error: Error) {
      queued?.waiting = false
      queued?.failed = true
      failureCallback?(error)
    }

    guard let client = self.client else {
      fail(HotlineClientError.notConnected)
      return
    }

    var fullPath: [String] = []
    if path.count > 1 {
      fullPath = Array(path[0..<path.count-1])
    }

    Task { @MainActor [weak self] in
      guard let self else {
        fail(CancellationError())
        return
      }

      // Request download from server
      let result: (referenceNumber: UInt32, transferSize: UInt32, fileSize: Int, waitingCount: Int)?
      do {
        result = try await client.downloadFile(name: fileName, path: fullPath)
      }
      catch {
        self.displayError(error, message: (error as? HotlineClientError)?.userMessage)
        fail(error)
        return
      }

      guard let result,
            let server = self.server,
            let address = server.address as String?
      else {
        fail(HotlineClientError.invalidResponse)
        return
      }

      let referenceNumber = result.referenceNumber

      // Create transfer info for tracking (stored globally in AppState), or start the one shown
      // waiting for its turn.
      let transfer = queued ?? TransferInfo(
        reference: referenceNumber,
        title: fileName,
        size: UInt(result.transferSize),
        serverID: self.id,
        serverName: self.serverName ?? self.serverTitle
      )
      transfer.referenceNumber = referenceNumber
      transfer.size = UInt(result.transferSize)
      transfer.waiting = false
      // In the server's line, if all its slots are full, until it starts.
      transfer.queuePosition = result.waitingCount > 0 ? result.waitingCount : nil
      transfer.isUpload = false
      // Over TLS, as its connection is.
      transfer.isSecure = self.secureConnection != nil
      transfer.downloadCallback = callback
      transfer.progressCallback = progressCallback
      if queued == nil {
        AppState.shared.addTransfer(transfer)
      }

      // Create download client
      let endpoint = self.transferEndpoint(for: server)
      let downloadClient = HotlineFileDownloadClient(
        address: address,
        port: endpoint.port,
        tls: endpoint.tls,
        reference: referenceNumber,
        size: result.transferSize
      )

      // Create and store the download task
      let downloadTask = Task { @MainActor [weak self] in
        guard self != nil else {
          failureCallback?(CancellationError())
          return
        }

        do {
          // Download file with progress tracking
          let location: HotlineDownloadLocation = if let destination {
            .url(destination)
          } else {
            .url(Prefs.shared.resolvedDownloadFolder.generateUniqueFileURL(filename: fileName))
          }

          let fileURL: URL = try await downloadClient.download(to: location) { progress in
            switch progress {
            case .preparing: break
            case .unconnected, .connected, .connecting:
              transfer.progressCallback?(transfer)
            case .transfer(name: _, size: _, total: _, progress: let progress, speed: let speed, estimate: let estimate):
              transfer.queuePosition = nil
              transfer.timeRemaining = estimate
              transfer.speed = speed
              transfer.progress = progress
              transfer.progressCallback?(transfer)
            case .error(_):
              transfer.failed = true
            case .completed(url: let url):
              transfer.completed = true
              transfer.fileURL = url
            }
          }

          // Mark as completed
          transfer.progress = 1.0

          // Call completion callback
          transfer.downloadCallback?(transfer)
          fileURL.notifyDownloadFinished()

          self?.postTransferNotification("Downloaded \(fileName)", transfer: transfer)
          if Prefs.shared.playSounds && Prefs.shared.playFileTransferCompleteSound {
            SoundEffects.play(.transferComplete)
          }

          print("HotlineState: Download complete - \(fileURL.path)")

        } catch is CancellationError {
          // Download was cancelled, from the transfers list, or the Finder, and comes off the list,
          // as the list's own button takes it off.
          if transfer.queuePosition != nil {
            // Out of the server's line too, for the next one there.
            Task { await client.killDownload(reference: referenceNumber) }
          }
          transfer.cancelled = true
          AppState.shared.cancelTransfer(id: transfer.id)
          failureCallback?(CancellationError())
          print("HotlineState: Download cancelled")

        } catch {
          // Mark as failed
          transfer.failed = true
          failureCallback?(error)
          self?.postTransferNotification("Couldn't download \(fileName)", transfer: transfer)
          print("HotlineState: Download failed - \(error)")
        }

        AppState.shared.unregisterTransferTask(for: transfer.id)
      }

      // Store the task in AppState so it can be cancelled later
      AppState.shared.registerTransferTask(downloadTask, transferID: transfer.id, client: downloadClient)
    }
  }

  /// Download a folder and its contents from the server.
  ///
  /// - Parameters:
  ///   - folderName: Name of the folder to download
  ///   - path: Path components to the folder (includes the foldername as last component)
  ///   - destination: Optional destination URL. If nil, downloads to Downloads folder.
  ///   - progressCallback: Optional callback for progress updates (receives TransferInfo)
  ///   - callback: Optional completion callback (receives TransferInfo and final folder URL)
  ///   - transfer: How it's been shown, waiting its turn, if it has, to start, rather than a new one
  ///   - failureCallback: Optional callback for when it doesn't download, once, with why
  @MainActor
  func downloadFolder(
    _ folderName: String,
    path: [String],
    to destination: URL? = nil,
    transfer queued: TransferInfo? = nil,
    progress progressCallback: ((TransferInfo) -> Void)? = nil,
//    itemProgress itemProgressCallback: ((TransferInfo, String, Int, Int) -> Void)? = nil,
    complete callback: ((TransferInfo) -> Void)? = nil,
    failed failureCallback: ((Error) -> Void)? = nil
  ) {
    // Shown failed, if it was shown waiting, and why, once.
    func fail(_ error: Error) {
      queued?.waiting = false
      queued?.failed = true
      failureCallback?(error)
    }

    guard let client = self.client else {
      fail(HotlineClientError.notConnected)
      return
    }

    var fullPath: [String] = []
    if path.count > 1 {
      fullPath = Array(path[0..<path.count-1])
    }

    Task { @MainActor [weak self] in
      guard let self else {
        fail(CancellationError())
        return
      }

      // Request folder download from server, saying why it won't, as for a file.
      let result: (referenceNumber: UInt32, transferSize: UInt32, itemCount: Int, waitingCount: Int)?
      do {
        result = try await client.downloadFolder(name: folderName, path: fullPath)
      }
      catch {
        self.displayError(error, message: (error as? HotlineClientError)?.userMessage)
        fail(error)
        return
      }

      guard let result,
            let server = self.server,
            let address = server.address as String?
      else {
        fail(HotlineClientError.invalidResponse)
        return
      }

      let referenceNumber = result.referenceNumber

      // Create transfer info for tracking (stored globally in AppState), or start the one shown
      // waiting for its turn.
      let transfer = queued ?? TransferInfo(
        reference: referenceNumber,
        title: folderName,
        size: UInt(result.transferSize),
        serverID: self.id,
        serverName: self.serverName ?? self.serverTitle
      )
      transfer.referenceNumber = referenceNumber
      transfer.size = UInt(result.transferSize)
      transfer.waiting = false
      // In the server's line, if all its slots are full, until it starts.
      transfer.queuePosition = result.waitingCount > 0 ? result.waitingCount : nil
      transfer.isFolder = true
      transfer.folderName = folderName
      transfer.isUpload = false
      // Over TLS, as its connection is.
      transfer.isSecure = self.secureConnection != nil
      transfer.downloadCallback = callback
      transfer.progressCallback = progressCallback
      if queued == nil {
        AppState.shared.addTransfer(transfer)
      }

      // Create download client
      let endpoint = self.transferEndpoint(for: server)
      let downloadClient = HotlineFolderDownloadClient(
        address: address,
        port: endpoint.port,
        tls: endpoint.tls,
        reference: referenceNumber,
        size: result.transferSize,
        itemCount: result.itemCount
      )

      // Create and store the download task
      let downloadTask = Task { @MainActor [weak self] in
        guard self != nil else {
          failureCallback?(CancellationError())
          return
        }

        do {
          // Download folder with progress tracking
          let location: HotlineDownloadLocation = if let destination {
            .url(destination)
          } else {
            .url(Prefs.shared.resolvedDownloadFolder.generateUniqueFileURL(filename: folderName))
          }

          let folderURL = try await downloadClient.download(to: location, progress: { progress in
            switch progress {
            case .preparing:
              break
            case .unconnected, .connected, .connecting:
              transfer.progressCallback?(transfer)
            case .transfer(name: _, size: _, total: _, progress: let progress, speed: let speed, estimate: let estimate):
              transfer.queuePosition = nil
              transfer.timeRemaining = estimate
              transfer.speed = speed
              transfer.progress = progress
              transfer.progressCallback?(transfer)
            case .error(_):
              transfer.failed = true
            case .completed(url: let url):
              transfer.completed = true
              transfer.fileURL = url
            }
          }, items: { item in
            transfer.title = item.fileName
            transfer.fileName = item.fileName
          })

          // Mark as completed
          transfer.progress = 1.0
          transfer.fileName = nil
          transfer.title = folderName // Reset title to folder name

          // Call completion callback
          transfer.downloadCallback?(transfer)

          folderURL.notifyDownloadFinished()

          self?.postTransferNotification("Downloaded \(folderName)", transfer: transfer)
          if Prefs.shared.playSounds && Prefs.shared.playFileTransferCompleteSound {
            SoundEffects.play(.transferComplete)
          }

          print("HotlineState: Folder download complete - \(folderURL.path)")

        } catch is CancellationError {
          // Download was cancelled, from the transfers list, or the Finder, and comes off the list,
          // as the list's own button takes it off.
          if transfer.queuePosition != nil {
            // Out of the server's line too, for the next one there.
            Task { await client.killDownload(reference: referenceNumber) }
          }
          transfer.cancelled = true
          AppState.shared.cancelTransfer(id: transfer.id)
          failureCallback?(CancellationError())
          print("HotlineState: Folder download cancelled")
        } catch {
          // Mark as failed
          transfer.failed = true
          failureCallback?(error)
          self?.postTransferNotification("Couldn't download \(folderName)", transfer: transfer)
          print("HotlineState: Folder download failed - \(error)")
        }

        AppState.shared.unregisterTransferTask(for: transfer.id)
      }

      // Store transfer, with what downloads it, for stopping it to stop that, which the task
      // being cancelled doesn't, as it's waiting on one of the client's own.
      AppState.shared.registerTransferTask(downloadTask, transferID: transfer.id, client: downloadClient)
    }
  }

  /// Upload a folder to the server.
  ///
  /// - Parameters:
  ///   - folderURL: URL to the folder on disk to upload
  ///   - path: Destination path on the server where the folder should be uploaded
  ///   - progressCallback: Optional callback for progress updates (receives TransferInfo)
  ///   - itemProgressCallback: Optional callback for per-item updates (receives TransferInfo with current file info)
  ///   - callback: Optional completion callback (receives TransferInfo when upload is complete)
  ///   - transfer: How it's been shown, waiting its turn, if it has, to start, rather than a new one
  ///   - failureCallback: Optional callback for when it doesn't upload, once, with why
  @MainActor
  func uploadFolder(
    url folderURL: URL,
    path: [String],
    progress progressCallback: ((TransferInfo) -> Void)? = nil,
    itemProgress itemProgressCallback: ((TransferInfo, String, Int, Int) -> Void)? = nil,
    complete callback: ((TransferInfo) -> Void)? = nil,
    transfer queued: TransferInfo? = nil,
    failed failureCallback: ((Error) -> Void)? = nil
  ) {
    // Shown failed, if it was shown waiting, and why, once.
    func fail(_ error: Error) {
      queued?.waiting = false
      queued?.failed = true
      failureCallback?(error)
    }

    guard let client = self.client else {
      fail(HotlineClientError.notConnected)
      return
    }

    let folderName = folderURL.lastPathComponent

    guard folderURL.isFileURL, !folderName.isEmpty else {
      print("HotlineState: Not a valid folder URL")
      fail(CocoaError(.fileReadInvalidFileName))
      return
    }

    let folderPath = folderURL.path(percentEncoded: false)

    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: folderPath, isDirectory: &isDirectory),
          isDirectory.boolValue == true else {
      print("HotlineState: URL is not a folder")
      fail(CocoaError(.fileReadNoSuchFile))
      return
    }

    // Get the total size of the folder (all files)
    guard let (folderSize, fileCount, tooLarge) = FileManager.default.getFolderSize(folderURL) else {
      print("HotlineState: Could not determine folder size")
      fail(CocoaError(.fileReadUnknown))
      return
    }
    // All of it or none of it, rather than a folder that's missing a file on the server.
    if let tooLarge {
      self.displayError(HotlineTransferClientError.tooLarge, message: String(localized: "“\(tooLarge.lastPathComponent)” in “\(folderName)” is too large to upload. Hotline can send files up to 4 GB."))
      fail(HotlineTransferClientError.tooLarge)
      return
    }

    print("HotlineState: Requesting upload for folder '\(folderName)' - \(fileCount) items, \(folderSize) bytes total")

    Task { @MainActor [weak self] in
      guard let self else {
        fail(CancellationError())
        return
      }

      // Request folder upload from server.
      // The enumerator already omits the root folder, so report the full item count the server should expect.
      let reportedItemCount = fileCount
      print("HotlineState: Reporting \(reportedItemCount) items to server (enumerated count)")
      // Saying why the server won't take it, as for a file.
      let reference: UInt32?
      do {
        // Into a folder of the same name that's there, as from an upload of it that didn't finish:
        // classic servers take one only when told so, and then skip what they have, and pick up
        // what they have part of, as Mobius does anyway.
        let listed = try? await self.getFileList(path: path, suppressErrors: true, preferCache: true)
        let resuming = listed.map { Self.hasFolder(named: folderName, in: $0) } ?? false
        reference = try await client.uploadFolder(name: folderName, path: path, fileCount: reportedItemCount, totalSize: UInt32(clamping: folderSize), resuming: resuming)
      }
      catch {
        self.displayError(error, message: (error as? HotlineClientError)?.userMessage)
        fail(error)
        return
      }
      guard let referenceNumber = reference,
            let server = self.server,
            let address = server.address as String?
      else {
        print("HotlineState: Failed to get upload reference from server")
        fail(HotlineClientError.invalidResponse)
        return
      }

      // Invalidate cache for the upload destination
      self.invalidateFileListCache(for: path, includingAncestors: true)

      print("HotlineState: Got folder upload reference: \(referenceNumber)")

      // Create upload client
      let endpoint = self.transferEndpoint(for: server)
      guard let uploadClient = HotlineFolderUploadClient(
        folderURL: folderURL,
        address: address,
        port: endpoint.port,
        tls: endpoint.tls,
        reference: referenceNumber
      ) else {
        print("HotlineState: Failed to create folder upload client")
        fail(HotlineTransferClientError.failedToTransfer)
        return
      }

      // Create transfer info for tracking (stored globally in AppState), or start the one shown
      // waiting for its turn.
      let transfer = queued ?? TransferInfo(
        reference: referenceNumber,
        title: folderName,
        size: UInt(folderSize),
        serverID: self.id,
        serverName: self.serverName ?? self.serverTitle
      )
      transfer.referenceNumber = referenceNumber
      transfer.size = UInt(folderSize)
      transfer.waiting = false
      transfer.isFolder = true
      transfer.isUpload = true
      // Over TLS, as its connection is.
      transfer.isSecure = self.secureConnection != nil
      transfer.uploadCallback = callback
      transfer.progressCallback = progressCallback
      if queued == nil {
        AppState.shared.addTransfer(transfer)
      }

      // Create and store the upload task
      let uploadTask = Task { @MainActor [weak self] in
        guard self != nil else {
          failureCallback?(CancellationError())
          return
        }

        do {
          // Upload folder with progress tracking
          try await uploadClient.upload(progress: { progress in
            switch progress {
            case .preparing:
              break
            case .unconnected, .connected, .connecting:
              break
            case .transfer(name: _, size: _, total: _, progress: let progress, speed: let speed, estimate: let estimate):
              transfer.timeRemaining = estimate
              transfer.speed = speed
              transfer.progress = progress
              transfer.progressCallback?(transfer)
            case .error(_):
              transfer.failed = true
            case .completed(url: _):
              transfer.completed = true
            }
          }, itemProgress: { itemInfo in
            // Update transfer title with current file being uploaded
            transfer.title = "\(itemInfo.fileName) (\(itemInfo.itemNumber)/\(itemInfo.totalItems))"
            itemProgressCallback?(transfer, itemInfo.fileName, itemInfo.itemNumber, itemInfo.totalItems)
          })

          // Mark as completed
          transfer.progress = 1.0
          transfer.title = folderName // Reset title to folder name

          // Call completion callback
          transfer.uploadCallback?(transfer)

          self?.postTransferNotification("Uploaded \(folderName)", transfer: transfer)
          if Prefs.shared.playSounds && Prefs.shared.playFileTransferCompleteSound {
            SoundEffects.play(.transferComplete)
          }

          print("HotlineState: Folder upload complete - \(folderName)")

        } catch is CancellationError {
          // Upload was cancelled, from the transfers list, or the Finder, and comes off the list, as
          // the list's own button takes it off.
          transfer.cancelled = true
          AppState.shared.cancelTransfer(id: transfer.id)
          failureCallback?(CancellationError())
          print("HotlineState: Folder upload cancelled")
        } catch {
          // Mark as failed
          transfer.failed = true
          failureCallback?(error)
          self?.postTransferNotification("Couldn't upload \(folderName)", transfer: transfer)
          print("HotlineState: Folder upload failed - \(error)")
        }

        AppState.shared.unregisterTransferTask(for: transfer.id)
      }

      // Store the task in AppState so it can be cancelled later, with what uploads it, for stopping it
      // to stop that, which the task being cancelled doesn't, as it's waiting on one of the client's
      // own.
      AppState.shared.registerTransferTask(uploadTask, transferID: transfer.id, client: uploadClient)
    }
  }

  /// Upload a file to the server.
  ///
  /// - Parameters:
  ///   - transfer: How it's been shown, waiting its turn, if it has, to start, rather than a new one
  ///   - failureCallback: Optional callback for when it doesn't upload, once, with why
  func uploadFile(url fileURL: URL, path: [String], transfer queued: TransferInfo? = nil, complete callback: ((TransferInfo) -> Void)? = nil, failed failureCallback: ((Error) -> Void)? = nil) {
    // Shown failed, if it was shown waiting, and why, once.
    func fail(_ error: Error) {
      queued?.waiting = false
      queued?.failed = true
      failureCallback?(error)
    }

    guard let client = self.client else {
      fail(HotlineClientError.notConnected)
      return
    }

    let fileName = fileURL.lastPathComponent

    print("UPLOAD FILE: \(fileName) \(fileURL)")

    guard fileURL.isFileURL, !fileName.isEmpty else {
      print("HotlineState: Not a valid file URL")
      fail(CocoaError(.fileReadInvalidFileName))
      return
    }

    let filePath = fileURL.path(percentEncoded: false)

    var fileIsDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: filePath, isDirectory: &fileIsDirectory),
          fileIsDirectory.boolValue == false else {
      print("HotlineState: File is a directory")
      fail(CocoaError(.fileReadNoSuchFile))
      return
    }

    // The file as it's sent, headers and all its forks, which an upload can say the size of up to
    // 4 GB.
    let file: HotlineFlattenedFile
    do {
      file = try HotlineFlattenedFile(file: fileURL)
    }
    catch HotlineTransferClientError.tooLarge {
      self.displayError(HotlineTransferClientError.tooLarge, message: String(localized: "“\(fileName)” is too large to upload. Hotline can send files up to 4 GB."))
      fail(HotlineTransferClientError.tooLarge)
      return
    }
    catch {
      print("HotlineState: Could not determine file size")
      fail(error)
      return
    }
    let payloadSize = file.wholeSize

    Task { @MainActor [weak self] in
      guard let self else {
        fail(CancellationError())
        return
      }

      // Picking up an upload of it that didn't finish, when the server has one, as classic servers
      // turn away all of it sent again, and Mobius adds it to what's there.
      let listed = try? await self.getFileList(path: path, suppressErrors: true, preferCache: true)
      let unfinished = listed.flatMap { Self.unfinishedUpload(named: fileName, in: $0) }
      if let unfinished, unfinished.fileSize > UInt(file.dataForkSize) + UInt(file.resourceForkSize) {
        // More than there is of this file, so not an upload of it.
        let error = HotlineTransferClientError.failedToTransfer
        self.displayError(error, message: String(localized: "An unfinished upload named “\(fileName)” is in this folder already. Rename your file to upload it."))
        fail(error)
        return
      }

      let upload: (referenceNumber: UInt32, resume: HotlineFileResumeData?)?
      do {
        do {
          upload = try await client.uploadFile(name: fileName, path: path, size: UInt32(payloadSize), resuming: unfinished != nil)
        }
        catch HotlineClientError.serverError where unfinished != nil {
          // Not one to pick up after all, as when it's been finished or taken away since it was
          // listed, so all of it, as usual.
          upload = try await client.uploadFile(name: fileName, path: path, size: UInt32(payloadSize))
        }
      }
      catch {
        self.displayError(error, message: (error as? HotlineClientError)?.userMessage)
        fail(error)
        return
      }

      // Request upload from server
      guard let upload,
            let server = self.server,
            let address = server.address as String?
      else {
        print("HotlineState: Failed to get upload reference from server")
        fail(HotlineClientError.invalidResponse)
        return
      }

      // Invalidate cache for the upload destination
      self.invalidateFileListCache(for: path, includingAncestors: true)

      let referenceNumber = upload.referenceNumber
      print("HotlineState: Got upload reference: \(referenceNumber)")

      // Create upload client, to send what the server doesn't have of it.
      let endpoint = self.transferEndpoint(for: server)
      guard let uploadClient = HotlineFileUploadClient(
        fileURL: fileURL,
        address: address,
        port: endpoint.port,
        tls: endpoint.tls,
        reference: referenceNumber,
        resume: upload.resume
      ) else {
        print("HotlineState: Failed to create upload client")
        fail(HotlineTransferClientError.failedToTransfer)
        return
      }

      // Create transfer info for tracking (stored globally in AppState), or start the one shown
      // waiting for its turn.
      let transfer = queued ?? TransferInfo(
        reference: referenceNumber,
        title: fileName,
        size: UInt(payloadSize),
        serverID: self.id,
        serverName: self.serverName ?? self.serverTitle
      )
      transfer.referenceNumber = referenceNumber
      transfer.size = UInt(payloadSize)
      transfer.waiting = false
      transfer.isUpload = true
      // Over TLS, as its connection is.
      transfer.isSecure = self.secureConnection != nil
      transfer.uploadCallback = callback
      if queued == nil {
        AppState.shared.addTransfer(transfer)
      }

      // Create and store the upload task
      let uploadTask = Task { @MainActor [weak self] in
        guard self != nil else {
          failureCallback?(CancellationError())
          return
        }

        do {
          // Upload file with progress tracking
          try await uploadClient.upload { progress in
            switch progress {
            case .preparing:
              break
            case .unconnected, .connected, .connecting:
              break
            case .transfer(name: _, size: _, total: _, progress: let progress, speed: let speed, estimate: let estimate):
              transfer.timeRemaining = estimate
              transfer.speed = speed
              transfer.progress = progress
            case .error(_):
              transfer.failed = true
            case .completed(url: _):
              transfer.completed = true
            }
          }

          // Mark as completed
          transfer.progress = 1.0

          // Call completion callback
          transfer.uploadCallback?(transfer)

          self?.postTransferNotification("Uploaded \(fileName)", transfer: transfer)
          if Prefs.shared.playSounds && Prefs.shared.playFileTransferCompleteSound {
            SoundEffects.play(.transferComplete)
          }

          print("HotlineState: Upload complete - \(fileName)")

        } catch is CancellationError {
          // Upload was cancelled, from the transfers list, and comes off it, as the list's own button
          // takes it off.
          transfer.cancelled = true
          AppState.shared.cancelTransfer(id: transfer.id)
          failureCallback?(CancellationError())
          print("HotlineState: Upload cancelled")
        } catch {
          // Mark as failed
          transfer.failed = true
          failureCallback?(error)
          self?.postTransferNotification("Couldn't upload \(fileName)", transfer: transfer)
          print("HotlineState: Upload failed - \(error)")
        }

        AppState.shared.unregisterTransferTask(for: transfer.id)
      }

      // Store the transfer, with what uploads it, for stopping it to stop that
      AppState.shared.registerTransferTask(uploadTask, transferID: transfer.id, client: uploadClient)
    }
  }

  /// An upload of `name` that didn't finish, among what's listed of the folder it's going to: an
  /// incomplete file, of type 'HTft' and creator 'HTLC', as classic servers and Mobius list one,
  /// under its name, or from a Windows server, with ".hpf" after it.
  static func unfinishedUpload(named name: String, in files: [FileInfo]) -> FileInfo? {
    files.first { file in
      file.isIncomplete && (file.name == name || file.name == name + ".hpf")
    }
  }

  /// Whether a folder of `name` is among what's listed of a folder
  static func hasFolder(named name: String, in files: [FileInfo]) -> Bool {
    files.contains { $0.isFolder && $0.name == name }
  }

  /// Uploads files and folders to a folder on the server, one after another, in turn, as some
  /// servers take only so many at once from each person, and turn away the rest. Each is in the
  /// transfers list from the start, waiting its turn, and the folder's listed again as each gets
  /// there.
  @MainActor
  func enqueueUploads(_ fileURLs: [URL], to path: [String]) {
    for fileURL in fileURLs {
      var isFolder: ObjCBool = false
      guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false), isDirectory: &isFolder) else {
        continue
      }
      let transfer = TransferInfo(
        reference: 0,
        title: fileURL.lastPathComponent,
        size: isFolder.boolValue ? 0 : UInt(FileManager.default.getFlattenedFileSize(fileURL) ?? 0),
        serverID: self.id,
        serverName: self.serverName ?? self.serverTitle
      )
      transfer.isUpload = true
      // Over TLS, as its connection is.
      transfer.isSecure = self.secureConnection != nil
      transfer.isFolder = isFolder.boolValue
      transfer.waiting = true
      AppState.shared.addTransfer(transfer)
      self.queuedUploads.append((fileURL, path, transfer))
    }

    guard self.uploadQueue == nil else {
      return
    }
    self.uploadQueue = Task { @MainActor [weak self] in
      while let self, !self.queuedUploads.isEmpty {
        let upload = self.queuedUploads.removeFirst()
        // Not one taken off the transfers list while it waited.
        guard AppState.shared.transfers.contains(where: { $0.id == upload.transfer.id }) else {
          continue
        }
        if await self.upload(upload.fileURL, to: upload.path, as: upload.transfer) {
          let _ = try? await self.getFileList(path: upload.path)
        }
      }
      self?.uploadQueue = nil
    }
  }

  /// A download waiting its turn: what it is, where it goes, how it's shown, and who's told once it's
  /// done.
  struct QueuedDownload {
    let name: String
    let path: [String]
    let isFolder: Bool
    let destination: URL?
    let transfer: TransferInfo
    let finished: ((Error?) -> Void)?
  }

  /// Downloads files and folders one after another, as uploads go, each in the transfers list from
  /// the start, waiting its turn, to where it's asked for, or the downloads folder, and says when
  /// each is there, or why it isn't, as for one dropped on the Finder, which waits to be told.
  @MainActor
  func enqueueDownload(_ file: FileInfo, to destination: URL? = nil, finished: ((Error?) -> Void)? = nil) {
    let transfer = TransferInfo(
      reference: 0,
      title: file.name,
      size: file.isFolder ? 0 : file.fileSize,
      serverID: self.id,
      serverName: self.serverName ?? self.serverTitle
    )
    transfer.isFolder = file.isFolder
    transfer.folderName = file.isFolder ? file.name : nil
    transfer.waiting = true
    AppState.shared.addTransfer(transfer)
    self.queuedDownloads.append(QueuedDownload(name: file.name, path: file.path, isFolder: file.isFolder, destination: destination, transfer: transfer, finished: finished))

    guard self.downloadQueue == nil else {
      return
    }
    self.downloadQueue = Task { @MainActor [weak self] in
      while let self, !self.queuedDownloads.isEmpty {
        let download = self.queuedDownloads.removeFirst()
        // Not one taken off the transfers list while it waited.
        guard AppState.shared.transfers.contains(where: { $0.id == download.transfer.id }) else {
          download.finished?(CancellationError())
          continue
        }
        // Not in the call to `finished`, which, when there's no one to tell, would skip it.
        let error = await self.download(download)
        download.finished?(error)
      }
      self?.downloadQueue = nil
    }
  }

  /// Downloads one that's had its turn, and says, once it's done, why it didn't get there, if it
  /// didn't.
  @MainActor
  private func download(_ download: QueuedDownload) async -> Error? {
    await withCheckedContinuation { continuation in
      if download.isFolder {
        self.downloadFolder(download.name, path: download.path, to: download.destination, transfer: download.transfer, complete: { _ in continuation.resume(returning: nil) }, failed: { continuation.resume(returning: $0) })
      }
      else {
        self.downloadFile(download.name, path: download.path, to: download.destination, transfer: download.transfer, complete: { _ in continuation.resume(returning: nil) }, failed: { continuation.resume(returning: $0) })
      }
    }
  }

  /// A download moving up in the server's line, as the server says, while it's waiting there, and
  /// not once it's started, which it might say after, or for one that isn't shown, like a preview's.
  @MainActor
  func handleDownloadQueued(reference: UInt32, position: Int) {
    guard let transfer = AppState.shared.transfers.first(where: { $0.serverID == self.id && $0.referenceNumber == reference && !$0.isUpload }),
          !transfer.done, transfer.progress == 0 else {
      return
    }
    transfer.queuePosition = position > 0 ? position : nil
  }

  /// Moves files and folders, by where they are, into a folder on the server, one after another,
  /// but not one into itself, or where it is already, and lists again where they were and where
  /// they've gone, and what those are in, whose counts of what's in them change.
  @MainActor
  func moveItems(at paths: [[String]], to folder: [String]) async {
    guard let client = self.client else {
      return
    }
    var changed: Set<[String]> = []
    var failure: Error?
    // Not what's in a folder that's moved too, which goes along with it.
    let paths = paths.filter { path in !paths.contains { $0.count < path.count && path.starts(with: $0) } }
    for path in paths {
      guard let name = path.last else {
        continue
      }
      let parent = Array(path.dropLast())
      guard parent != folder, !folder.starts(with: path) else {
        continue
      }
      do {
        try await client.moveFile(name: name, path: parent, to: folder)
        changed.formUnion([parent, folder])
      }
      catch {
        failure = failure ?? error
      }
    }
    // Why the first that couldn't be moved wasn't, once, and not for each.
    if let failure {
      self.displayError(failure, message: (failure as? HotlineClientError)?.userMessage)
    }
    if !changed.isEmpty, self.client === client { self.refreshServerSearch() }
    for path in changed.union(changed.filter { !$0.isEmpty }.map { Array($0.dropLast()) }) {
      self.invalidateFileListCache(for: path)
      let _ = try? await self.getFileList(path: path)
    }
  }

  /// Uploads one that's had its turn, and says, once it's done, whether it got there.
  @MainActor
  private func upload(_ fileURL: URL, to path: [String], as transfer: TransferInfo) async -> Bool {
    await withCheckedContinuation { continuation in
      if transfer.isFolder {
        self.uploadFolder(url: fileURL, path: path, complete: { _ in continuation.resume(returning: true) }, transfer: transfer, failed: { _ in continuation.resume(returning: false) })
      }
      else {
        self.uploadFile(url: fileURL, path: path, transfer: transfer, complete: { _ in continuation.resume(returning: true) }, failed: { _ in continuation.resume(returning: false) })
      }
    }
  }

  @MainActor
  func previewFile(_ fileName: String, path: [String], complete callback: ((PreviewFileInfo?) -> Void)? = nil) {
    guard let client = self.client else {
      callback?(nil)
      return
    }

    var fullPath: [String] = []
    if path.count > 1 {
      fullPath = Array(path[0..<path.count-1])
    }

    Task { @MainActor in
      guard let result = try? await client.downloadFile(name: fileName, path: fullPath, preview: true),
            let server = self.server,
            let address = server.address as String?
      else {
        callback?(nil)
        return
      }

      let info = PreviewFileInfo(
        id: result.referenceNumber,
        address: address,
        port: server.port,
        tlsPort: self.secureConnection?.port,
        size: Int(result.transferSize),
        name: fileName
      )

      callback?(info)
    }
  }

  /// Part of a file, without downloading all of it: up to `length` bytes of its data fork from
  /// `offset`, and the size the transfer gives the data fork, which is all of it from the start.
  /// From anywhere else, servers differ on what they give.
  @MainActor
  func readFile(_ fileName: String, path: [String], from offset: Int, length: Int) async throws -> (data: Data, size: Int) {
    guard let client = self.client, let server = self.server else {
      throw HotlineClientError.notConnected
    }

    var fullPath: [String] = []
    if path.count > 1 {
      fullPath = Array(path[0..<path.count-1])
    }

    print("HotlineState: Reading \(length) bytes of \(fileName) from \(offset)")
    guard let transfer = try await client.downloadFile(name: fileName, path: fullPath, dataOffset: offset) else {
      throw HotlineClientError.invalidResponse
    }
    print("HotlineState: Transfer \(transfer.referenceNumber) for \(fileName), transfer size \(transfer.transferSize), file size \(transfer.fileSize), waiting \(transfer.waitingCount)")
    let endpoint = self.transferEndpoint(for: server)
    let reader = HotlineFilePreviewClient(
      fileName: fileName,
      address: server.address,
      port: endpoint.port,
      tls: endpoint.tls,
      reference: transfer.referenceNumber,
      size: transfer.transferSize
    )
    return try await reader.read(upTo: length)
  }

  /// A transfer of a file from `offset` in its data fork, to read as it comes, as a preview that
  /// plays while it downloads does.
  @MainActor
  func streamFile(_ fileName: String, path: [String], from offset: Int) async throws -> HotlineFileStream {
    guard let client = self.client, let server = self.server else {
      throw HotlineClientError.notConnected
    }

    var fullPath: [String] = []
    if path.count > 1 {
      fullPath = Array(path[0..<path.count-1])
    }

    guard let transfer = try await client.downloadFile(name: fileName, path: fullPath, dataOffset: offset) else {
      throw HotlineClientError.invalidResponse
    }
    print("HotlineState: Transfer \(transfer.referenceNumber) for \(fileName) from \(offset), transfer size \(transfer.transferSize), waiting \(transfer.waitingCount)")
    let endpoint = self.transferEndpoint(for: server)
    return HotlineFileStream(
      address: server.address,
      port: endpoint.port,
      tls: endpoint.tls,
      reference: transfer.referenceNumber,
      size: Int(transfer.transferSize),
      fromStart: offset == 0
    )
  }

  /// A file's resource fork, up to `limit` bytes of it, without its data fork, which is
  /// `dataForkSize` long.
  @MainActor
  func readResourceFork(_ fileName: String, path: [String], dataForkSize: Int, limit: Int) async throws -> Data {
    guard let client = self.client, let server = self.server else {
      throw HotlineClientError.notConnected
    }

    var fullPath: [String] = []
    if path.count > 1 {
      fullPath = Array(path[0..<path.count-1])
    }

    print("HotlineState: Reading the resource fork of \(fileName), after its \(dataForkSize)-byte data fork")
    guard let transfer = try await client.downloadFile(name: fileName, path: fullPath, dataOffset: dataForkSize) else {
      throw HotlineClientError.invalidResponse
    }
    print("HotlineState: Transfer \(transfer.referenceNumber) for \(fileName), transfer size \(transfer.transferSize), file size \(transfer.fileSize), waiting \(transfer.waitingCount)")
    let endpoint = self.transferEndpoint(for: server)
    let reader = HotlineFilePreviewClient(
      fileName: fileName,
      address: server.address,
      port: endpoint.port,
      tls: endpoint.tls,
      reference: transfer.referenceNumber,
      size: transfer.transferSize
    )
    return try await reader.readResourceFork(upTo: limit)
  }

  // MARK: - Pictures

  /// A picture among this server's files, whole, for its preview in what someone's written: no
  /// bigger than `limit`, and only if the server sends it now, rather than after others waiting in
  /// its queue, so a preview never holds up anyone's downloads. Read one at a time, and once for a
  /// picture shown more than once. `path` ends with its name. `started` is called as it starts to
  /// come.
  func readPicture(at path: [String], limit: Int, started: () -> Void) async throws -> Data {
    // Its turn, after any being read before it, each handing the turn on as it's done.
    if self.isReadingPicture {
      await withCheckedContinuation { continuation in
        self.pictureTurns.append(continuation)
      }
    }
    self.isReadingPicture = true
    defer {
      if self.pictureTurns.isEmpty {
        self.isReadingPicture = false
      }
      else {
        self.pictureTurns.removeFirst().resume()
      }
    }

    let key = path.joined(separator: "\0") as NSString
    if let data = self.recentPictures.object(forKey: key) {
      return data as Data
    }
    // Not wanted anymore, after waiting.
    try Task.checkCancellation()
    guard let client = self.client, let server = self.server, let name = path.last else {
      throw ServerPictureError.disconnected
    }
    guard self.access?.contains(.canDownloadFiles) == true else {
      throw ServerPictureError.notAllowed
    }
    let folder = Array(path.dropLast())

    // How big it is, before anything's sent, which says too whether it's there, as some servers
    // answer for a file that isn't as if it were, with nothing in it.
    let details: FileDetails?
    do {
      details = try await client.getFileInfo(name: name, path: folder)
    }
    catch HotlineClientError.serverError {
      throw ServerPictureError.missing
    }
    guard let details, details.size > 0 else {
      throw ServerPictureError.missing
    }
    guard details.size <= limit else {
      throw ServerPictureError.tooBig
    }

    // Turned away, as for too many downloads at once, or waiting behind others, is only for now.
    let transfer: (referenceNumber: UInt32, transferSize: UInt32, fileSize: Int, waitingCount: Int)?
    do {
      transfer = try await client.downloadFile(name: name, path: folder)
    }
    catch HotlineClientError.serverError {
      throw ServerPictureError.busy
    }
    guard let transfer else {
      throw ServerPictureError.busy
    }
    let endpoint = self.transferEndpoint(for: server)
    let reader = HotlineFilePreviewClient(
      fileName: name,
      address: server.address,
      port: endpoint.port,
      tls: endpoint.tls,
      reference: transfer.referenceNumber,
      size: transfer.transferSize
    )
    guard transfer.waitingCount == 0 else {
      await reader.decline()
      throw ServerPictureError.busy
    }
    started()

    // Given up on if it stops coming, at less than 16 KB a second, so it doesn't keep the others
    // waiting.
    let seconds = max(60, Double(details.size) / 16_384)
    let (data, size) = try await withThrowingTaskGroup(of: (data: Data, size: Int).self) { group in
      group.addTask {
        try await reader.read(upTo: limit)
      }
      group.addTask {
        try await Task.sleep(for: .seconds(seconds))
        throw ServerPictureError.stalled
      }
      defer {
        group.cancelAll()
      }
      guard let first = try await group.next() else {
        throw ServerPictureError.stalled
      }
      return first
    }
    guard size <= limit else {
      throw ServerPictureError.tooBig
    }
    guard !data.isEmpty else {
      throw ServerPictureError.missing
    }
    self.recentPictures.setObject(data as NSData, forKey: key, cost: data.count)
    return data
  }

  // MARK: - File Search

  @MainActor
  func startFileSearch(query: String, startPath: [String] = []) {
    let text = self.supportsFileSearch ? query : query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard HotlineFileSearch.validQuery(text) else {
      self.cancelFileSearch()
      return
    }

    self.fileSearchSession?.cancel()
    self.resetFileSearchState()
    self.fileSearchQuery = text
    self.fileSearchStatus = .searching(processed: 0, pending: 0)
    self.fileSearchScannedFolders = 0
    self.fileSearchCurrentPath = self.supportsFileSearch ? nil : []

    let session = HotlineStateFileSearchSession(hotlineState: self, query: text, config: self.fileSearchConfig, startPath: startPath)
    self.fileSearchSession = session

    Task { await session.start() }
  }

  func refreshServerSearch() {
    guard self.supportsFileSearch, let session = self.fileSearchSession else { return }
    self.startFileSearch(query: self.fileSearchQuery, startPath: session.startPath)
  }

  @MainActor
  func cancelFileSearch(clearResults: Bool = true) {
    guard let session = self.fileSearchSession else {
      if clearResults {
        self.resetFileSearchState()
      } else if !self.fileSearchResults.isEmpty {
        self.fileSearchStatus = .cancelled(processed: self.fileSearchScannedFolders)
        self.fileSearchCurrentPath = nil
      }
      return
    }

    session.cancel()
    self.fileSearchSession = nil
    self.fileSearchCurrentPath = nil

    if clearResults {
      self.resetFileSearchState()
    } else {
      self.fileSearchStatus = .cancelled(processed: self.fileSearchScannedFolders)
    }
  }

  @MainActor
  func clearFileListCache() {
    guard !self.fileListCache.isEmpty else {
      return
    }

    self.fileListCache.removeAll(keepingCapacity: false)
  }

  @MainActor
  fileprivate func searchSession(_ session: HotlineStateFileSearchSession, didEmit matches: [FileInfo], processed: Int, pending: Int) {
    guard self.fileSearchSession === session else {
      return
    }

    var appended: [FileInfo] = []
    for match in matches {
      let key = self.searchPathKey(for: match.path)
      if self.fileSearchResultKeys.insert(key).inserted {
        appended.append(match)
      }
    }

    if !appended.isEmpty {
      self.fileSearchResults.append(contentsOf: appended)
    }

    self.fileSearchScannedFolders = processed
    self.fileSearchStatus = .searching(processed: processed, pending: pending)
  }

  @MainActor
  fileprivate func searchSession(_ session: HotlineStateFileSearchSession, didFocusOn path: [String]) {
    guard self.fileSearchSession === session else {
      return
    }

    self.fileSearchCurrentPath = path
  }

  @MainActor
  fileprivate func searchSessionDidFinish(_ session: HotlineStateFileSearchSession, processed: Int, pending: Int, completed: Bool) {
    guard self.fileSearchSession === session else {
      return
    }

    self.fileSearchScannedFolders = processed
    self.fileSearchSession = nil
    self.fileSearchCurrentPath = nil

    if completed {
      self.fileSearchStatus = .completed(processed: processed)
    } else {
      self.fileSearchStatus = .cancelled(processed: processed)
    }
  }

  fileprivate func cachedListingForSearch(path: [String], ttl: TimeInterval) -> (items: [FileInfo], isFresh: Bool)? {
    self.cachedFileList(for: path, ttl: ttl, allowStale: true)
  }

  // MARK: - File Tree Helpers

  /// Ensures that each folder in `path` exists in the file tree,
  /// creating placeholder folder nodes where needed so that
  /// `findFile(in:at:)` can reach the deepest level.
  private func ensureIntermediateFolders(for path: [String]) {
    var currentFiles = self.files
    var currentList: (get: () -> [FileInfo], set: ([FileInfo]) -> Void) = (
      get: { self.files },
      set: { self.files = $0 }
    )

    for i in 0..<path.count {
      let name = path[i]
      if let existing = currentFiles.first(where: { $0.name == name && $0.isFolder }) {
        if existing.children == nil {
          existing.children = []
        }
        let parent = existing
        currentList = (
          get: { parent.children ?? [] },
          set: { parent.children = $0 }
        )
        currentFiles = existing.children ?? []
      } else {
        // Create a placeholder folder
        let folderPath = Array(path.prefix(i + 1))
        let placeholder = FileInfo(folderName: name, path: folderPath)
        var list = currentList.get()
        list.append(placeholder)
        currentList.set(list)
        let parent = placeholder
        currentList = (
          get: { parent.children ?? [] },
          set: { parent.children = $0 }
        )
        currentFiles = []
      }
    }
  }

  private func findFile(in filesToSearch: [FileInfo], at path: [String]) -> FileInfo? {
    guard !path.isEmpty, !filesToSearch.isEmpty else { return nil }

    let currentName = path[0]

    for file in filesToSearch {
      if file.name == currentName {
        if path.count == 1 {
          return file
        } else if let subfiles = file.children {
          let remainingPath = Array(path[1...])
          return self.findFile(in: subfiles, at: remainingPath)
        }
      }
    }

    return nil
  }

  // MARK: - File Search Helpers

  private func searchPathKey(for path: [String]) -> String {
    path.joined(separator: "\u{001F}")
  }

  func resetFileSearchState() {
    self.fileSearchResults = []
    self.fileSearchResultKeys.removeAll(keepingCapacity: true)
    self.fileSearchStatus = .idle
    self.fileSearchQuery = ""
    self.fileSearchScannedFolders = 0
    self.fileSearchCurrentPath = nil
  }

  // MARK: - File Cache Helpers

  private func shouldBypassFileCache(for path: [String]) -> Bool {
    guard let folderName = path.last else {
      return false
    }

    let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)

    if trimmed.range(of: "upload", options: [.caseInsensitive]) != nil {
      return true
    }

    if trimmed.range(of: "dropbox", options: [.caseInsensitive]) != nil {
      return true
    }

    if trimmed.range(of: "drop box", options: [.caseInsensitive]) != nil {
      return true
    }

    return false
  }

  private func cachedFileList(for path: [String], ttl: TimeInterval, allowStale: Bool) -> (items: [FileInfo], isFresh: Bool)? {
    guard ttl > 0 else {
      return nil
    }

    if self.shouldBypassFileCache(for: path) {
      return nil
    }

    let key = self.searchPathKey(for: path)
    guard let entry = self.fileListCache[key] else {
      return nil
    }

    let age = Date().timeIntervalSince(entry.timestamp)
    let isFresh = age <= ttl
    if !allowStale && !isFresh {
      return nil
    }

    return (entry.files, isFresh)
  }

  private func storeFileListInCache(_ files: [FileInfo], for path: [String]) {
    guard self.fileSearchConfig.cacheTTL > 0 else {
      return
    }

    if self.shouldBypassFileCache(for: path) {
      return
    }

    let key = self.searchPathKey(for: path)
    self.fileListCache[key] = FileListCacheEntry(files: files, timestamp: Date())
    self.pruneFileListCacheIfNeeded()
  }

  private func pruneFileListCacheIfNeeded() {
    let limit = self.fileSearchConfig.maxCachedFolders
    guard limit > 0, self.fileListCache.count > limit else {
      return
    }

    let excess = self.fileListCache.count - limit
    guard excess > 0 else { return }

    let sortedKeys = self.fileListCache.sorted { lhs, rhs in
      lhs.value.timestamp < rhs.value.timestamp
    }

    for index in 0..<excess {
      let key = sortedKeys[index].key
      self.fileListCache.removeValue(forKey: key)
    }
  }

  private func invalidateFileListCache(for path: [String], includingAncestors: Bool = false) {
    guard !self.fileListCache.isEmpty else {
      return
    }

    var currentPath = path
    while true {
      let key = self.searchPathKey(for: currentPath)
      self.fileListCache.removeValue(forKey: key)

      if !includingAncestors || currentPath.isEmpty {
        break
      }

      currentPath.removeLast()
      if currentPath.isEmpty {
        let rootKey = self.searchPathKey(for: currentPath)
        self.fileListCache.removeValue(forKey: rootKey)
        break
      }
    }
  }
}

// MARK: - File Search Session

@MainActor
final class HotlineStateFileSearchSession {
  private struct FolderTask {
    let path: [String]
    let depth: Int
    let isHot: Bool
  }

  private weak var hotlineState: HotlineState?
  private let queryTokens: [String]
  private let config: FileSearchConfig
  fileprivate let startPath: [String]

  private var queue: [FolderTask] = []
  private var visited: Set<String> = []
  private var loopHistogram: [String: Int] = [:]

  private var processedCount: Int = 0
  private var currentDelay: TimeInterval
  private var isCancelled = false

  init(hotlineState: HotlineState, query: String, config: FileSearchConfig, startPath: [String] = []) {
    self.hotlineState = hotlineState
    self.queryTokens = query.lowercased().split(separator: " ").map(String.init)
    self.config = config
    self.startPath = startPath
    self.currentDelay = config.initialDelay
  }

  func start() async {
    guard let hotlineState else {
      return
    }

    await Task.yield()
    guard !self.isCancelled, hotlineState.fileSearchSession === self else { return }

    if hotlineState.supportsFileSearch {
      // The server owns matching and scope. Never fall back to walking the tree
      // after a refusal, a timeout or an incomplete answer.
      do {
        guard let client = hotlineState.client else { throw HotlineClientError.notConnected }
        let answer = try await client.searchFiles(query: hotlineState.fileSearchQuery, path: self.startPath)
        guard hotlineState.fileSearchSession === self, hotlineState.client === client else { return }
        hotlineState.fileSearchResults = answer.files.map { FileInfo(hotlineFile: $0, searchResult: true) }
        hotlineState.fileSearchStatus = answer.incomplete ? .partial : .completed(processed: 0)
      } catch {
        guard hotlineState.fileSearchSession === self else { return }
        hotlineState.fileSearchResults = []
        hotlineState.fileSearchStatus = .failed((error as? HotlineClientError)?.userMessage ?? error.localizedDescription)
        hotlineState.fileSearchSession = nil
      }
      return
    }

    if !self.startPath.isEmpty {
      hotlineState.searchSession(self, didFocusOn: self.startPath)
      let startFiles = try? await hotlineState.getFileList(path: self.startPath, suppressErrors: true, preferCache: true)
      self.processedCount = max(self.processedCount, 1)
      self.processListing(startFiles ?? [], depth: 0, parentPath: self.startPath, parentIsHot: false)
    } else if !hotlineState.filesLoaded {
      hotlineState.searchSession(self, didFocusOn: [])
      let rootFiles = try? await hotlineState.getFileList(path: [], suppressErrors: true, preferCache: true)
      self.processedCount = max(self.processedCount, 1)
      self.processListing(rootFiles ?? [], depth: 0, parentPath: [], parentIsHot: false)
    } else {
      hotlineState.searchSession(self, didFocusOn: [])
      self.processedCount = max(self.processedCount, 1)
      self.processListing(hotlineState.files, depth: 0, parentPath: [], parentIsHot: false)
    }

    while !self.queue.isEmpty && !self.isCancelled {
      await Task.yield()

      guard let task = self.dequeueNextTask() else {
        continue
      }

      if self.shouldSkip(path: task.path, depth: task.depth) {
        hotlineState.searchSession(self, didEmit: [], processed: self.processedCount, pending: self.queue.count)
        continue
      }

      hotlineState.searchSession(self, didFocusOn: task.path)
      self.visited.insert(self.pathKey(for: task.path))

      if let cached = hotlineState.cachedListingForSearch(path: task.path, ttl: self.config.cacheTTL) {
        if cached.isFresh {
          self.processedCount += 1
          self.processListing(cached.items, depth: task.depth, parentPath: task.path, parentIsHot: task.isHot)
          continue
        } else {
          self.processListing(cached.items, depth: task.depth, parentPath: task.path, parentIsHot: task.isHot)
        }
      }

      let children = try? await hotlineState.getFileList(path: task.path, suppressErrors: true)
      self.processedCount += 1

      if self.isCancelled {
        break
      }

      self.processListing(children ?? [], depth: task.depth, parentPath: task.path, parentIsHot: task.isHot)

      await self.applyBackoff()
    }

    hotlineState.searchSessionDidFinish(self, processed: self.processedCount, pending: self.queue.count, completed: !self.isCancelled)
  }

  func cancel() {
    self.isCancelled = true
  }

  private func processListing(_ items: [FileInfo], depth: Int, parentPath: [String], parentIsHot: Bool) {
    guard let hotlineState else {
      return
    }

    var matches: [FileInfo] = []
    var folderEntries: [(file: FileInfo, isHot: Bool)] = []
    var hasFileMatch = false

    for file in items {
      let matchesName = self.nameMatchesQuery(file.name)

      if matchesName {
        matches.append(file)
        if !file.isFolder {
          hasFileMatch = true
        }
      }

      if file.isFolder && !file.isAppBundle {
        folderEntries.append((file, matchesName))
      }
    }

    var remainingBurst = 0
    if self.config.hotBurstLimit > 0 && (parentIsHot || hasFileMatch) {
      remainingBurst = self.config.hotBurstLimit
    }

    if remainingBurst > 0 {
      var candidateIndices: [Int] = []
      for index in folderEntries.indices where !folderEntries[index].isHot {
        candidateIndices.append(index)
      }

      if !candidateIndices.isEmpty {
        candidateIndices.shuffle()
        for index in candidateIndices {
          folderEntries[index].isHot = true
          remainingBurst -= 1
          if remainingBurst == 0 {
            break
          }
        }
      }
    }

    for entry in folderEntries {
      self.enqueueFolder(entry.file, depth: depth + 1, markHot: entry.isHot)
    }

    hotlineState.searchSession(self, didEmit: matches, processed: self.processedCount, pending: self.queue.count)
  }

  private func enqueueFolder(_ folder: FileInfo, depth: Int, markHot: Bool) {
    guard !self.isCancelled else { return }
    guard depth <= self.config.maxDepth else { return }

    let path = folder.path
    let key = self.pathKey(for: path)
    guard !self.visited.contains(key) else { return }

    if self.exceedsLoopThreshold(for: path) {
      return
    }

    self.queue.append(FolderTask(path: path, depth: depth, isHot: markHot))
  }

  private func dequeueNextTask() -> FolderTask? {
    guard !self.queue.isEmpty else {
      return nil
    }

    if self.queue.count == 1 {
      return self.queue.removeFirst()
    }

    let currentDepth = self.queue[0].depth
    var lastSameDepthIndex = 0
    var hotIndices: [Int] = []

    for index in 0..<self.queue.count {
      let candidate = self.queue[index]
      if candidate.depth == currentDepth {
        lastSameDepthIndex = index
        if candidate.isHot {
          hotIndices.append(index)
        }
      } else {
        break
      }
    }

    let selectionPool: [Int]
    if !hotIndices.isEmpty {
      selectionPool = hotIndices
    } else {
      selectionPool = Array(0...lastSameDepthIndex)
    }

    let randomIndex = selectionPool.randomElement() ?? 0
    return self.queue.remove(at: randomIndex)
  }

  private func shouldSkip(path: [String], depth: Int) -> Bool {
    if self.isCancelled {
      return true
    }

    if depth > self.config.maxDepth {
      return true
    }

    let key = self.pathKey(for: path)
    if self.visited.contains(key) {
      return true
    }

    return false
  }

  private func nameMatchesQuery(_ name: String) -> Bool {
    guard !self.queryTokens.isEmpty else { return false }
    let lowercased = name.lowercased()
    return self.queryTokens.allSatisfy { lowercased.contains($0) }
  }

  private func exceedsLoopThreshold(for path: [String]) -> Bool {
    guard self.config.loopRepetitionLimit > 0 else { return false }
    guard let last = path.last else { return false }
    let parent = path.dropLast()

    guard let previousIndex = parent.lastIndex(of: last) else {
      return false
    }

    let suffix = Array(path[previousIndex...])
    let key = suffix.joined(separator: "\u{001F}")
    let count = (self.loopHistogram[key] ?? 0) + 1
    self.loopHistogram[key] = count
    return count > self.config.loopRepetitionLimit
  }

  private func pathKey(for path: [String]) -> String {
    path.joined(separator: "\u{001F}")
  }

  private func applyBackoff() async {
    guard !self.isCancelled else { return }

    if self.processedCount > self.config.initialBurstCount {
      self.currentDelay = min(self.config.maxDelay, max(self.config.initialDelay, self.currentDelay * self.config.backoffMultiplier))
    }

    guard self.currentDelay > 0 else {
      return
    }

    let nanoseconds = UInt64(self.currentDelay * 1_000_000_000)
    try? await Task.sleep(nanoseconds: nanoseconds)
  }
}

/// Why a picture among a server's files isn't previewed.
enum ServerPictureError: Error {
  /// It isn't there, or can't be seen.
  case missing
  /// It's more than a preview's worth.
  case tooBig
  /// The account can't download files.
  case notAllowed
  /// The server's busy with other downloads, or would keep it waiting behind them.
  case busy
  /// It stopped coming.
  case stalled
  /// The connection to the server's gone.
  case disconnected

  /// Whether it's so for good, rather than only for now, to be tried again later. One that isn't
  /// there may be soon, as a link to a picture can come before the picture's done uploading.
  var isFinal: Bool {
    switch self {
    case .tooBig:
      true
    case .missing, .notAllowed, .busy, .stalled, .disconnected:
      false
    }
  }
}
