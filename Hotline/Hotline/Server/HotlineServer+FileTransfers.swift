#if os(macOS)
import Foundation
import NetSocket

/// Downloading and uploading files: the requests for them, and sending and taking them in over
/// their transfer connections, off the server's actor, a piece at a time.
extension HotlineServer {
  // MARK: - Requests

  /// 202: a file to download, which waits in line if it can't go yet, as the reply says with its
  /// place. With resume data, each fork picks up where it says. A preview is only its data, as it
  /// is, and an empty one is nothing at all, with no transfer.
  func downloadFile(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id], let (share, name, path) = self.transferTarget(of: request, from: id, isFolder: false) else {
      return
    }
    let isPreview = request.getField(type: .fileTransferOptions)?.getInteger() == 2
    let resume = isPreview ? nil : request.getField(type: .fileResumeData).flatMap { HotlineFileResumeData(from: $0.data) }
    let asker = self.asker(session)
    let found = await Self.attempt { try share.outgoing(name, in: path, as: asker) }
    guard self.sessions[id] != nil else {
      return
    }
    let outgoing: HotlineServerShare.Outgoing
    switch found {
    case .success(let found):
      outgoing = found
    case .failure(let failure):
      self.refuseTransfer(request, from: id, isFolder: false, saying: Self.saying(failure))
      return
    }
    let item = outgoing.item
    let size = isPreview ? Int64(item.dataSize) : HotlineServerFlattened.Plan(item: item, comment: outgoing.comment, resume: resume).size
    if isPreview, size == 0 {
      self.reply(to: request, in: id) { reply, _ in
        reply.setFieldUInt32(type: .transferSize, val: 0)
      }
      return
    }
    if let refusal = self.offerRefusal(for: id) {
      self.refuseTransfer(request, from: id, isFolder: false, saying: refusal)
      return
    }
    let fileSize = Int64(isPreview ? item.dataSize : item.dataSize + item.resourceSize)
    let download = Download(name: name, path: path, resume: resume, isPreview: isPreview, shownPath: outgoing.shownPath, size: size, fileSize: fileSize)
    guard let reference = self.offer(.download(download), to: id) else {
      return
    }
    let place = self.offers[reference]?.place ?? 0
    self.reply(to: request, in: id) { reply, _ in
      reply.setFieldUInt32(type: .referenceNumber, val: reference)
      reply.setFieldUInt32(type: .transferSize, val: UInt32(clamping: size))
      reply.setFieldUInt32(type: .fileSize, val: UInt32(clamping: isPreview ? item.dataSize : item.dataSize + item.resourceSize))
      if place > 0 {
        reply.setFieldUInt16(type: .waitingCount, val: UInt16(clamping: place))
      }
    }
  }

  /// 203: a file to upload, which goes only where uploads are allowed, and never over anything.
  /// One picked up again is told how much of it's there already. Past how many can go at once,
  /// it's turned away, to try again, as no client waits in line to upload.
  func uploadFile(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard let share = self.files else {
      self.refuseTransfer(request, from: id, isFolder: false, saying: Self.notSharing)
      return
    }
    guard let field = request.getField(type: .fileName), !field.data.isEmpty, field.data.count <= 1_024,
          let path = HotlineServerShare.Path(field: request.getField(type: .filePath)) else {
      self.refuseTransfer(request, from: id, isFolder: false, saying: Self.saying(.badName))
      return
    }
    let name = self.text(Array(field.data), from: session)
    let resuming = request.getField(type: .fileTransferOptions)?.getInteger() == 1
    let size = Int64(request.getField(type: .transferSize)?.getInteger() ?? 0)
    if let refusal = self.uploadRefusal(for: id) {
      self.refuseTransfer(request, from: id, isFolder: false, saying: refusal)
      return
    }
    let asker = self.asker(session)
    let found = await Self.attempt { () throws -> HotlineServerShare.Incoming in
      let incoming = try share.incoming(named: name, in: path, resuming: resuming, as: asker)
      guard share.hasRoom(for: size) else {
        throw HotlineServerShareFailure.noRoom
      }
      return incoming
    }
    guard self.sessions[id] != nil else {
      return
    }
    let incoming: HotlineServerShare.Incoming
    switch found {
    case .success(let found):
      incoming = found
    case .failure(let failure):
      self.refuseTransfer(request, from: id, isFolder: false, saying: Self.saying(failure))
      return
    }
    // Two uploads never go to one place, so neither's taken for the other. Into a drop box,
    // someone who can't see in is only told the name's taken.
    if self.isUploading(to: incoming.key) {
      self.refuseTransfer(request, from: id, isFolder: false, saying: Self.saying(incoming.isIntoDropBox && !asker.seesDropBoxes ? .exists : .busy))
      return
    }
    if let refusal = self.uploadRefusal(for: id) ?? self.offerRefusal(for: id) {
      self.refuseTransfer(request, from: id, isFolder: false, saying: refusal)
      return
    }
    let upload = Upload(name: name, path: path, resume: incoming.resume, shownPath: incoming.shownPath, key: incoming.key, size: size)
    guard let reference = self.offer(.upload(upload), to: id) else {
      return
    }
    self.reply(to: request, in: id) { reply, _ in
      reply.setFieldUInt32(type: .referenceNumber, val: reference)
      if let resume = incoming.resume {
        reply.setFieldData(type: .fileResumeData, val: HotlineServerFlattened.resumeData(resume))
      }
    }
  }

  // MARK: - Refusing

  /// What a download asks for, as `target` finds it, or nil, refusing it, and noting that, when
  /// nothing's shared, or it doesn't name anything.
  func transferTarget(of request: HotlineTransaction, from id: Int, isFolder: Bool) -> (HotlineServerShare, [UInt8], HotlineServerShare.Path)? {
    guard let share = self.files else {
      self.refuseTransfer(request, from: id, isFolder: isFolder, saying: Self.notSharing)
      return nil
    }
    guard let name = request.getField(type: .fileName)?.data, !name.isEmpty, name.count <= 255,
          let path = HotlineServerShare.Path(field: request.getField(type: .filePath)) else {
      self.refuseTransfer(request, from: id, isFolder: isFolder, saying: Self.saying(.notFound))
      return nil
    }
    return (share, Array(name), path)
  }

  /// Refuses a download or upload someone asked for, telling them why, and notes it in the
  /// activity: what they asked for, as they wrote it, and what they were told. The same asked for
  /// again, and refused again, is counted into one entry while it keeps happening.
  func refuseTransfer(_ request: HotlineTransaction, from id: Int, isFolder: Bool, saying reason: String) {
    self.replyError(to: request, in: id, reason)
    guard let session = self.sessions[id] else {
      return
    }
    let isUpload = request.type == .uploadFile || request.type == .uploadFolder
    let refused = HotlineServerActivity.RefusedTransfer(isUpload: isUpload, path: self.askedFor(in: request, from: session), isFolder: isFolder, reason: reason)
    let about = self.entry(.transferRefused, about: session)
    self.activity.count(.transferRefused, visitor: session.visitor, key: refused.detail, lull: HotlineServerActivityLog.lull) { entry in
      entry.name = about.name
      entry.login = about.login
      entry.address = about.address
    }
  }

  /// What a request asks for, as a path in the shared folder, read as its sender writes, for the
  /// activity, whatever's there, and however it's written.
  private func askedFor(in request: HotlineTransaction, from session: Session) -> String {
    let folders = HotlineServerShare.Path(field: request.getField(type: .filePath))?.components ?? []
    let name = request.getField(type: .fileName).map { Array($0.data.prefix(1_024)) }
    return (folders + (name.map { [$0] } ?? [])).map { self.text($0, from: session) }.joined(separator: "/")
  }

  /// Whether an upload's offered or going to `key`, or into it, or to a folder it's in.
  func isUploading(to key: String) -> Bool {
    self.offers.values.contains { offer in
      guard let other = offer.uploadKey else {
        return false
      }
      return other == key || other.hasPrefix(key + "/") || key.hasPrefix(other + "/")
    }
  }

  /// Why `owner` can't start another upload now, or nil if they can.
  func uploadRefusal(for owner: Int) -> String? {
    let limits = self.configuration.files.uploads
    let uploads = self.offers.values.filter(\.isUpload)
    let person = self.sessions[owner]?.person
    if limits.atOncePerPerson > 0, uploads.count(where: { $0.person == person }) >= limits.atOncePerPerson {
      return "You're uploading as many files at once as this server allows. Try again once one's done."
    }
    if limits.atOnce > 0, uploads.count >= limits.atOnce {
      return "This server is taking as many uploads as it can right now. Try again shortly."
    }
    return nil
  }

  // MARK: - Sending

  /// Sends a file: flattened, from its header on, with each fork from where it picks up, or, for a
  /// preview, only its data, as it is. Gives back where it is, and how big, for the activity.
  nonisolated func send(_ download: Download, for job: Job, over socket: NetSocket) async throws -> (shownPath: String, bytes: Int64) {
    let share = job.share
    let asker = job.asker
    let outgoing = try await HotlineServerWork.run {
      try share.outgoing(download.name, in: download.path, as: asker)
    }
    let item = outgoing.item
    if download.isPreview {
      try await self.stream(outgoing.file, resource: false, from: 0, to: item.dataSize, for: job, over: socket)
    } else {
      let plan = HotlineServerFlattened.Plan(item: item, comment: outgoing.comment, resume: download.resume)
      try await self.sendFlattened(outgoing.file, as: plan, for: job, over: socket)
    }
    return (outgoing.shownPath, Int64(item.dataSize + item.resourceSize))
  }

  /// Sends `file` flattened, as `plan` has it: its header, its info fork, then each fork from where
  /// it picks up. Without a file, it's one that's empty.
  nonisolated func sendFlattened(_ file: HotlineServerShare.Open?, as plan: HotlineServerFlattened.Plan, for job: Job, over socket: NetSocket) async throws {
    try await self.write(plan.start, for: job, over: socket)
    guard let file else {
      return
    }
    try await self.stream(file, resource: false, from: plan.dataOffset, to: plan.dataSize, for: job, over: socket)
    if plan.forkCount == 3 {
      try await self.write(plan.resourceStart, for: job, over: socket)
      try await self.stream(file, resource: true, from: plan.resourceOffset, to: plan.resourceSize, for: job, over: socket)
    }
  }

  /// Sends one of `file`'s forks, from `start` to `end`, a piece at a time.
  private nonisolated func stream(_ file: HotlineServerShare.Open, resource: Bool, from start: UInt64, to end: UInt64, for job: Job, over socket: NetSocket) async throws {
    var offset = start
    while offset < end {
      let count = Int(min(UInt64(job.chunkSize), end - offset))
      let at = offset
      let piece = try await HotlineServerWork.run {
        resource
          ? try HotlineServerFlattened.readResource(file.fd, at: at, count: count)
          : try HotlineServerFlattened.readData(file.fd, at: at, count: count)
      }
      // It got shorter as it went, so the rest of what the client was told can't come.
      guard !piece.isEmpty else {
        throw HotlineServerTransferFailure.changed
      }
      try await self.write(piece, for: job, over: socket)
      offset += UInt64(piece.count)
    }
  }

  /// Sends `data`, no faster than the transfer's allowed to go, ending it if it can't go within
  /// its timeout, as when the client's stopped reading.
  nonisolated func write(_ data: Data, for job: Job, over socket: NetSocket) async throws {
    for rate in job.rates {
      try await rate.take(data.count)
    }
    try await job.deadline.within(job.timeout) {
      try await socket.write(data)
    }
    self.statistics.sent(data.count)
    job.progress.add(data.count)
  }

  // MARK: - Taking In

  /// How often the disk's looked at, as an upload comes in, to see there's still room.
  static let roomCheckedEvery: UInt64 = 8 * 1024 * 1024

  /// Takes in a file someone's uploading: a flattened file, a fork at a time, none bigger than
  /// what's left of what the client said it was sending, if it said, written beside where it goes,
  /// which it goes to only once it's all in. One that stops partway is kept, to be picked up
  /// again. Gives back where it went, and how big it is.
  nonisolated func receive(_ upload: Upload, size: UInt32, for job: Job, over socket: NetSocket) async throws -> (shownPath: String, bytes: Int64) {
    let share = job.share
    let asker = job.asker
    let receiving = try await HotlineServerWork.run {
      try share.receiving(named: upload.name, in: upload.path, resume: upload.resume, as: asker)
    }
    let bytes = try await self.takeFlattened(into: receiving, size: size, share: share, for: job, over: socket)
    return (receiving.shownPath, bytes)
  }

  /// Takes in a flattened file, into `receiving`, and once it's all in, puts it where it goes.
  /// No fork's bigger than what's left of `size`, which the client said it's sending, if it said.
  /// Gives back how big it is.
  nonisolated func takeFlattened(into receiving: HotlineServerShare.Receiving, size: UInt32, share: HotlineServerShare, for job: Job, over socket: NetSocket) async throws -> Int64 {
    // What's left of what the client said it's sending, which nothing it sends can go past.
    var left: UInt64? = size > 0 ? UInt64(size) : nil
    func take(_ count: UInt64) throws {
      guard let rest = left else {
        return
      }
      guard count <= rest else {
        throw HotlineServerTransferFailure.malformed
      }
      left = rest - count
    }
    let header = try await self.read(HotlineFileHeader.DataSize, for: job, over: socket)
    try take(UInt64(header.count))
    guard let file = HotlineFileHeader(from: header), file.format == HotlineServerFileTypes.code("FILP"), file.forkCount <= 16 else {
      throw HotlineServerTransferFailure.malformed
    }
    var info: HotlineFileInfoFork?
    var data = receiving.dataOffset
    var resource = receiving.resourceOffset
    for _ in 0..<file.forkCount {
      // Classic clients stop once they've sent what they said they would.
      if left == 0 {
        break
      }
      let forkHeader = try await self.read(HotlineFileForkHeader.DataSize, for: job, over: socket)
      try take(UInt64(forkHeader.count))
      guard let fork = HotlineFileForkHeader(from: forkHeader), fork.compressionType == 0 else {
        throw HotlineServerTransferFailure.malformed
      }
      let forkSize = UInt64(fork.dataSize)
      try take(forkSize)
      switch fork.forkType {
      case HotlineFileForkType.data.rawValue:
        guard data + forkSize + resource <= HotlineServerShare.largestFile else {
          throw HotlineServerTransferFailure.tooBig
        }
        try await self.store(forkSize, in: receiving.file, resource: false, at: data, share: share, for: job, over: socket)
        data += forkSize
      case HotlineFileForkType.resource.rawValue:
        guard resource + forkSize <= HotlineServerFlattened.maxResourceSize, data + resource + forkSize <= HotlineServerShare.largestFile else {
          throw HotlineServerTransferFailure.tooBig
        }
        try await self.store(forkSize, in: receiving.file, resource: true, at: resource, share: share, for: job, over: socket)
        resource += forkSize
      default:
        // The info fork, or another, which is small, and only the info fork's kept.
        guard forkSize <= UInt64(HotlineServerFlattened.maxInfoSize) else {
          throw HotlineServerTransferFailure.malformed
        }
        let bytes = forkSize > 0 ? try await self.read(Int(forkSize), for: job, over: socket) : Data()
        if fork.forkType == HotlineFileForkType.info.rawValue {
          info = HotlineFileInfoFork(from: bytes)
        }
      }
    }
    let finalInfo = info
    try await HotlineServerWork.run {
      try share.finish(receiving, info: finalInfo)
    }
    return Int64(data + resource)
  }

  /// Takes in `count` bytes of a fork, writing them into `file` from `start`, a piece at a time,
  /// and stops if the disk's getting full.
  private nonisolated func store(
    _ count: UInt64, in file: HotlineServerShare.Open, resource: Bool, at start: UInt64,
    share: HotlineServerShare, for job: Job, over socket: NetSocket
  ) async throws {
    var offset = start
    let end = start + count
    var sinceLooked: UInt64 = 0
    while offset < end {
      let piece = try await self.read(upTo: Int(min(UInt64(job.chunkSize), end - offset)), for: job, over: socket)
      let at = offset
      try await HotlineServerWork.run {
        if resource {
          try HotlineServerFlattened.writeResource(piece, to: file.fd, at: at)
        } else {
          try HotlineServerFlattened.writeData(piece, to: file.fd, at: at)
        }
      }
      offset += UInt64(piece.count)
      sinceLooked += UInt64(piece.count)
      if sinceLooked >= Self.roomCheckedEvery {
        sinceLooked = 0
        guard share.hasRoom(for: 0) else {
          throw HotlineServerShareFailure.noRoom
        }
      }
    }
  }

  /// Takes in `count` bytes, no faster than the transfer's allowed to, ending it if they don't
  /// come within twice its timeout, as when the client's stopped sending.
  nonisolated func read(_ count: Int, for job: Job, over socket: NetSocket, within timeout: Duration? = nil) async throws -> Data {
    for rate in job.rates {
      try await rate.take(count)
    }
    let data = try await job.deadline.within(timeout ?? job.timeout * 2) {
      try await socket.read(count)
    }
    self.statistics.received(data.count)
    job.progress.add(data.count)
    return data
  }

  /// Takes in what's come, as soon as any has, up to `count` bytes, so an upload that stops
  /// partway keeps all of what came, no faster than the transfer's allowed to, ending it if
  /// nothing comes within twice its timeout.
  private nonisolated func read(upTo count: Int, for job: Job, over socket: NetSocket) async throws -> Data {
    let data = try await job.deadline.within(job.timeout * 2) {
      try await socket.read(upTo: count)
    }
    self.statistics.received(data.count)
    job.progress.add(data.count)
    for rate in job.rates {
      try await rate.take(data.count)
    }
    return data
  }
}

/// Why a transfer was ended partway.
enum HotlineServerTransferFailure: Error {
  /// What came isn't what a client sends.
  case malformed
  /// It's bigger than can be taken.
  case tooBig
  /// The file changed as it was sent.
  case changed
}
#endif
