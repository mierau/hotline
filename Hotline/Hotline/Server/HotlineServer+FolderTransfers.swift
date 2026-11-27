#if os(macOS)
import Foundation
import NetSocket

/// Downloading and uploading folders: everything in one, a file or folder at a time, over one
/// transfer connection, each side saying what it wants next, as classic clients and servers do.
extension HotlineServer {
  // MARK: - Requests

  /// 210: a folder to download, with everything in it, which waits in line as a file does. What's
  /// in it now is what's sent, as the reply says how many things that is, and a file that's gone by
  /// the time it's sent goes empty. An empty folder has nothing to fetch.
  func downloadFolder(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id], let (share, name, path) = self.transferTarget(of: request, from: id, isFolder: true) else {
      return
    }
    if let refusal = self.folderOfferRefusal(for: id) ?? self.offerRefusal(for: id) {
      self.refuseTransfer(request, from: id, isFolder: true, saying: refusal)
      return
    }
    let asker = self.asker(session)
    let found = await Self.attempt { try share.outgoingFolder(name, in: path, as: asker) }
    guard self.sessions[id] != nil else {
      return
    }
    let folder: HotlineServerShare.OutgoingFolder
    switch found {
    case .success(let found):
      folder = found
    case .failure(.tooBig):
      self.refuseTransfer(request, from: id, isFolder: true, saying: "That folder has too much in it to download at once.")
      return
    case .failure(let failure):
      self.refuseTransfer(request, from: id, isFolder: true, saying: Self.saying(failure))
      return
    }
    if folder.items.isEmpty {
      self.reply(to: request, in: id) { reply, _ in
        reply.setFieldUInt32(type: .transferSize, val: 0)
        reply.setFieldUInt16(type: .folderItemCount, val: 0)
      }
      return
    }
    if let refusal = self.folderOfferRefusal(for: id, items: folder.items.count) ?? self.offerRefusal(for: id) {
      self.refuseTransfer(request, from: id, isFolder: true, saying: refusal)
      return
    }
    let download = FolderDownload(name: name, path: path, shownPath: folder.shownPath, items: folder.items, size: Int64(folder.size))
    guard let reference = self.offer(.folderDownload(download), to: id) else {
      return
    }
    let place = self.offers[reference]?.place ?? 0
    self.reply(to: request, in: id) { reply, _ in
      reply.setFieldUInt32(type: .referenceNumber, val: reference)
      reply.setFieldUInt32(type: .transferSize, val: UInt32(clamping: folder.size))
      reply.setFieldUInt16(type: .folderItemCount, val: UInt16(clamping: folder.items.count))
      if place > 0 {
        reply.setFieldUInt16(type: .waitingCount, val: UInt16(clamping: place))
      }
    }
  }

  /// Why `owner` can't be offered another folder to download now, or nil if they can, adding
  /// `items` to what's offered: as many as one person can have, or as everyone together can.
  func folderOfferRefusal(for owner: Int, items: Int = 0) -> String? {
    let folders = self.offers.values.compactMap { offer -> (person: String, items: Int)? in
      guard case .folderDownload(let download) = offer.kind else { return nil }
      return (offer.person, download.items.count)
    }
    let person = self.sessions[owner]?.person
    if folders.count(where: { $0.person == person }) >= Self.maxFolderOffersPerPerson {
      return "You have as many folders waiting to download as this server allows. Try again once one's done."
    }
    if folders.count >= Self.maxFolderOffers || folders.reduce(items, { $0 + $1.items }) > Self.maxFolderItemsOffered {
      return "This server has too many folders waiting to download. Try again later."
    }
    return nil
  }

  /// 213: a folder to upload, with everything in it, which goes only where uploads are allowed. One
  /// that's there already is added to only when it's from an upload of theirs that stopped before
  /// everything came, and was worked on in the last week, whether or not that's asked, keeping
  /// what's there, and picking up files that are partly there. Any other has the name. One with
  /// nothing in it is just made.
  func uploadFolder(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard let share = self.files else {
      self.refuseTransfer(request, from: id, isFolder: true, saying: Self.notSharing)
      return
    }
    guard let field = request.getField(type: .fileName), !field.data.isEmpty, field.data.count <= 1_024,
          let path = HotlineServerShare.Path(field: request.getField(type: .filePath)) else {
      self.refuseTransfer(request, from: id, isFolder: true, saying: Self.saying(.badName))
      return
    }
    let name = self.text(Array(field.data), from: session)
    let count = max(0, request.getField(type: .folderItemCount)?.getInteger() ?? 0)
    let size = Int64(request.getField(type: .transferSize)?.getInteger() ?? 0)
    guard count <= HotlineServerShare.maxFolderItems else {
      self.refuseTransfer(request, from: id, isFolder: true, saying: "That folder has too much in it to upload at once.")
      return
    }
    if let refusal = self.uploadRefusal(for: id) {
      self.refuseTransfer(request, from: id, isFolder: true, saying: refusal)
      return
    }
    let asker = self.asker(session)
    let found = await Self.attempt { () throws -> (incoming: HotlineServerShare.Incoming, isNew: Bool) in
      let incoming = try share.incoming(named: name, in: path, resuming: false, folder: true, as: asker)
      guard share.hasRoom(for: size) else {
        throw HotlineServerShareFailure.noRoom
      }
      let isNew = count == 0 ? try share.receivingFolder(named: name, in: path, marking: false, as: asker).isNew : false
      return (incoming, isNew)
    }
    guard self.sessions[id] != nil else {
      return
    }
    let incoming: HotlineServerShare.Incoming
    switch found {
    case .success(let found):
      incoming = found.incoming
      // With nothing in it, it's done, and noted, if there wasn't one already.
      if count == 0 {
        self.reply(to: request, in: id)
        if found.isNew {
          self.noteChange(.folderMade, HotlineServerShare.Changed(isFolder: true, from: incoming.shownPath, to: incoming.shownPath), by: id)
        }
        return
      }
    case .failure(let failure):
      self.refuseTransfer(request, from: id, isFolder: true, saying: Self.saying(failure))
      return
    }
    if self.isUploading(to: incoming.key) {
      self.refuseTransfer(request, from: id, isFolder: true, saying: "That folder is already being uploaded.")
      return
    }
    if let refusal = self.uploadRefusal(for: id) ?? self.offerRefusal(for: id) {
      self.refuseTransfer(request, from: id, isFolder: true, saying: refusal)
      return
    }
    let upload = FolderUpload(name: name, path: path, count: count, shownPath: incoming.shownPath, key: incoming.key, size: size)
    guard let reference = self.offer(.folderUpload(upload), to: id) else {
      return
    }
    self.reply(to: request, in: id) { reply, _ in
      reply.setFieldUInt32(type: .referenceNumber, val: reference)
    }
  }

  // MARK: - Sending

  /// Sends a folder: for each thing in it, a header saying what it is, then, for a file the client
  /// asks for, its size and the file, flattened, from where the client says, if it has some of it.
  /// After each, but the last, the client says it's ready for the next. Gives back where the folder
  /// is, and how much of its files went.
  nonisolated func sendFolder(_ download: FolderDownload, for job: Job, over socket: NetSocket) async throws -> (shownPath: String, bytes: Int64) {
    let share = job.share
    let asker = job.asker
    let folder = try await HotlineServerWork.run {
      try share.outgoingFolderItself(download.name, in: download.path, as: asker)
    }
    var bytes: Int64 = 0
    for (index, item) in download.items.enumerated() {
      let isLast = index == download.items.count - 1
      let names = HotlineServerShare.names(of: index, in: download.items)
      try await self.write(HotlineServerShare.folderItemHeader(names, isFolder: item.isFolder), for: job, over: socket)
      if item.isFolder {
        if !isLast {
          _ = try await self.read(2, for: job, over: socket, within: job.timeout)
        }
        continue
      }
      let action = try await self.readAction(for: job, over: socket)
      guard action != .nextFile else {
        continue
      }
      var resume: HotlineFileResumeData?
      if action == .resumeFile {
        let length = Int(try await self.read(2, for: job, over: socket, within: job.timeout).read(UInt16.self, at: 0) ?? 0)
        guard length <= 1_024 else {
          throw HotlineServerTransferFailure.malformed
        }
        resume = HotlineFileResumeData(from: try await self.read(length, for: job, over: socket, within: job.timeout))
      }
      let file = try await HotlineServerWork.run {
        share.outgoing(names, in: folder.file, as: asker)
      }
      // One that's gone since goes empty, as the client was told there's something here.
      let plan = HotlineServerFlattened.Plan(
        item: file?.item ?? Self.emptyFile(named: names.last ?? ""), comment: file?.comment ?? "", resume: file == nil ? nil : resume
      )
      try await self.write(Data([UInt8](UInt32(clamping: plan.size), endian: .big)), for: job, over: socket)
      try await self.sendFlattened(file?.file, as: plan, for: job, over: socket)
      if let file {
        self.statistics.count(\.downloads)
        bytes += Int64(file.item.dataSize + file.item.resourceSize)
      }
      if !isLast {
        _ = try await self.read(2, for: job, over: socket, within: job.timeout)
      }
    }
    return (folder.shownPath, bytes)
  }

  /// A file with nothing in it, as one that's gone partway through a folder download is sent.
  static func emptyFile(named name: String) -> HotlineServerShare.Item {
    let (type, creator) = HotlineServerFileTypes.codes(forName: name)
    return HotlineServerShare.Item(
      name: HotlineServerShare.shownName(name), isFolder: false, type: type, creator: creator,
      dataSize: 0, resourceSize: 0, itemCount: 0, created: .now, modified: .now, isPartial: false
    )
  }

  // MARK: - Taking In

  /// Takes in a folder: tells the client it's ready, then for each thing it sends a header for,
  /// makes the folder, or says what it wants of the file: nothing, as it's there already, the rest
  /// of it, from where it is, or all of it, and takes that in. It says it's ready again after each.
  /// The folder's marked as theirs until it's all in, so if it stops, only they can pick it up.
  /// Gives back where the folder is, and how much of its files came.
  nonisolated func receiveFolder(_ upload: FolderUpload, for job: Job, over socket: NetSocket) async throws -> (shownPath: String, bytes: Int64) {
    let share = job.share
    let asker = job.asker
    let target = try await HotlineServerWork.run {
      try share.receivingFolder(named: upload.name, in: upload.path, marking: true, as: asker)
    }
    var bytes: Int64 = 0
    // Folders it's made, which are few, as each has to be said, and which use the disk too.
    var made = 0
    func madeMore(_ count: Int) throws {
      made += count
      guard made <= HotlineServerShare.maxFolderItems else {
        throw HotlineServerTransferFailure.tooBig
      }
      if count > 0, made % 1_000 < count, !share.hasRoom(for: 0) {
        throw HotlineServerShareFailure.noRoom
      }
    }
    try await self.write(Self.folderAction(.nextFile), for: job, over: socket)
    for _ in 0..<upload.count {
      let length = Int(try await self.read(2, for: job, over: socket, within: job.timeout).read(UInt16.self, at: 0) ?? 0)
      guard length >= 4, length <= 16 * 1_024 else {
        throw HotlineServerTransferFailure.malformed
      }
      guard let (isFolder, names) = Self.folderItem(try await self.read(length, for: job, over: socket, within: job.timeout), encoding: asker.encoding) else {
        throw HotlineServerTransferFailure.malformed
      }
      if isFolder {
        try madeMore(try await HotlineServerWork.run {
          try share.makeFolders(names, in: target.folder, as: asker).made
        })
        try await self.write(Self.folderAction(.nextFile), for: job, over: socket)
        continue
      }
      let diskName = names[names.count - 1]
      let parents = Array(names.dropLast())
      let (folder, madeNow, arrival) = try await HotlineServerWork.run {
        let (folder, made) = try share.makeFolders(parents, in: target.folder, as: asker)
        return (folder, made, share.arrival(of: diskName, in: folder, as: asker))
      }
      try madeMore(madeNow)
      var resume: HotlineFileResumeData?
      switch arrival {
      case .there:
        // Classic clients go straight on to the next.
        try await self.write(Self.folderAction(.nextFile), for: job, over: socket)
        continue
      case .partly(let there):
        resume = there
        let resumeData = HotlineServerFlattened.resumeData(there)
        var said = Self.folderAction(.resumeFile)
        said.append(contentsOf: [UInt8](UInt16(resumeData.count), endian: .big))
        said.append(resumeData)
        try await self.write(said, for: job, over: socket)
      case .new:
        try await self.write(Self.folderAction(.sendFile), for: job, over: socket)
      }
      let size = try await self.read(4, for: job, over: socket, within: job.timeout).read(UInt32.self, at: 0) ?? 0
      guard share.hasRoom(for: Int64(size)) else {
        throw HotlineServerShareFailure.noRoom
      }
      let shownPath = target.shownPath + "/" + HotlineServerShare.shownPath(names)
      let toldResume = resume
      let receiving = try await HotlineServerWork.run {
        try share.receiving(diskName, in: folder, shownPath: shownPath, resume: toldResume, as: asker)
      }
      bytes += try await self.takeFlattened(into: receiving, size: size, share: share, for: job, over: socket)
      self.statistics.count(\.uploads)
      try await self.write(Self.folderAction(.nextFile), for: job, over: socket)
    }
    try await HotlineServerWork.run {
      share.finished(folder: target.folder)
    }
    return (target.shownPath, bytes)
  }

  /// What one side of a folder transfer says it wants next.
  static func folderAction(_ action: HotlineFolderAction) -> Data {
    Data([UInt8](action.rawValue, endian: .big))
  }

  /// Reads what the client wants next, in a folder download.
  private nonisolated func readAction(for job: Job, over socket: NetSocket) async throws -> HotlineFolderAction {
    guard let raw = try await self.read(2, for: job, over: socket, within: job.timeout).read(UInt16.self, at: 0),
          let action = HotlineFolderAction(rawValue: raw) else {
      throw HotlineServerTransferFailure.malformed
    }
    return action
  }

  /// What a header in a folder upload says: whether it's a folder, and its names on disk from the
  /// folder being uploaded down, or nil for one that isn't a header, or names something that can't
  /// be made: an empty name, a hidden one, "..", or one that's too deep.
  static func folderItem(_ header: Data, encoding: HotlineTextEncoding) -> (isFolder: Bool, names: [String])? {
    let bytes = [UInt8](header)
    guard bytes.count >= 4 else {
      return nil
    }
    let isFolder = (UInt16(bytes[0]) << 8 | UInt16(bytes[1])) == 1
    let count = Int(bytes[2]) << 8 | Int(bytes[3])
    guard count >= 1, count <= HotlineServerShare.Path.maxDepth else {
      return nil
    }
    var names: [String] = []
    var offset = 4
    for _ in 0..<count {
      guard offset + 3 <= bytes.count else {
        return nil
      }
      let length = Int(bytes[offset + 2])
      offset += 3
      guard offset + length <= bytes.count,
            let text = HotlineServerShare.readings(of: Array(bytes[offset..<(offset + length)]), encoding: encoding).first,
            let name = HotlineServerShare.diskName(for: text) else {
        return nil
      }
      names.append(name)
      offset += length
    }
    return (isFolder, names)
  }
}
#endif
