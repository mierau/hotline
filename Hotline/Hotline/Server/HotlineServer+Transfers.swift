#if os(macOS)
import Foundation
import NetSocket

/// Transfers: what's offered to download or upload, by the reference number a transfer
/// connection gives for it, the line downloads wait in for their turn, and the connections that
/// send or take them.
///
/// An offer belongs to whoever asked for it, and goes when they do. It holds nothing open: what
/// it's for is found again in the shared folder, as they're allowed to see it then, once it goes.
extension HotlineServer {
  /// Something offered, by its reference number.
  struct Offer: Sendable {
    enum Kind: Sendable {
      case banner(Data)
      case download(Download)
      case upload(Upload)
      case folderDownload(FolderDownload)
      case folderUpload(FolderUpload)
    }

    enum State: Sendable, Equatable {
      /// In line for its turn, at this place.
      case waiting(place: Int)
      /// Its turn, until whoever it's for connects for it, or this.
      case ready(until: ContinuousClock.Instant)
      /// Going, over the transfer connection with this ID.
      case running(Int)
    }

    let kind: Kind
    /// The connection of whoever asked for it.
    let owner: Int
    /// Who they are, as how many they have at once is counted.
    let person: String
    /// Where they're connected from, which its transfer connection has to be from too.
    let address: String
    var state: State
    /// Which was asked for first, for the line.
    let order: Int
    /// Its entry in the activity, from when it was asked for until it ends, for all but banners.
    var activityID: Int64?

    /// Whether it waits in line, and counts toward how many downloads go at once.
    var isDownload: Bool {
      switch self.kind {
      case .download, .folderDownload: true
      default: false
      }
    }

    /// Whether it counts toward how many uploads go at once.
    var isUpload: Bool {
      switch self.kind {
      case .upload, .folderUpload: true
      default: false
      }
    }

    var isFolder: Bool {
      switch self.kind {
      case .folderDownload, .folderUpload: true
      default: false
      }
    }

    var isFolderDownload: Bool {
      if case .folderDownload = self.kind { true } else { false }
    }

    var isWaiting: Bool {
      if case .waiting = self.state { true } else { false }
    }

    var place: Int {
      if case .waiting(let place) = self.state { place } else { 0 }
    }

    /// Where an upload's going, which no other upload can go to while it's offered.
    var uploadKey: String? {
      switch self.kind {
      case .upload(let upload): upload.key
      case .folderUpload(let upload): upload.key
      default: nil
      }
    }
  }

  /// A file to download, as it was asked for, which is found again when it goes.
  struct Download: Sendable {
    let name: [UInt8]
    let path: HotlineServerShare.Path
    /// Where to pick it up from, when the client has some of it.
    let resume: HotlineFileResumeData?
    /// Only its data, as it is, for a look at it.
    let isPreview: Bool
    let shownPath: String
    /// How much the client was told it is.
    let size: Int64
    /// How big it is, its forks together, or its data, for a look at it, as the activity says.
    let fileSize: Int64
  }

  /// A file to upload, as it was asked for.
  struct Upload: Sendable {
    let name: String
    let path: HotlineServerShare.Path
    /// What the client was told there is of it already, for one picked up again.
    let resume: HotlineFileResumeData?
    let shownPath: String
    let key: String
    /// How much the client said it's sending, if it said.
    let size: Int64
  }

  /// A folder to download, as it was asked for, with what was in it then, which is what's sent.
  struct FolderDownload: Sendable {
    let name: [UInt8]
    let path: HotlineServerShare.Path
    let shownPath: String
    let items: [HotlineServerShare.FolderItem]
    let size: Int64
  }

  /// A folder to upload, as it was asked for.
  struct FolderUpload: Sendable {
    let name: String
    let path: HotlineServerShare.Path
    /// How many things in it the client said it's sending, folders and files.
    let count: Int
    let shownPath: String
    let key: String
    let size: Int64
  }

  /// Why a transfer going is ending, and who ended it, if not whoever it's for.
  struct TransferEnding: Sendable {
    let status: HotlineServerActivity.Transfer.Status
    var actor: HotlineServerVisitor.ID?
  }

  /// A transfer going, as the server keeps it, for showing.
  struct Running: Sendable {
    var transfer: HotlineServerTransfer
    let progress: HotlineServerProgress
    let deadline: HotlineServerDeadline
  }

  /// Transfers one person can have offered, waiting or going, at once, and one address, however
  /// many people are there, several times as many for an IPv6 /48.
  static let maxOffersPerPerson = 32
  static let maxOffersPerAddress = 64
  /// The same, for everyone together, banners included, so however many people there are, the
  /// connections and files open for them stay a number this Mac can have.
  static let maxOffers = 512
  /// Everything in folders waiting to be downloaded, all together, as each one holds a list of it.
  static let maxFolderItemsOffered = 100_000
  /// Folder downloads one person can have offered at once, and everyone together, as each holds a
  /// list of everything in it.
  static let maxFolderOffersPerPerson = 4
  static let maxFolderOffers = 64
  /// Banners offered to one person, not yet fetched. Any more and the oldest goes.
  static let maxBannerOffers = 2
  /// How long whoever a transfer's for has to connect for it once it's their turn. One waiting in
  /// line waits as long as it takes.
  static let readyFor: Duration = .seconds(120)
  /// How long sending a banner can take. They're small, so one that takes longer is going nowhere.
  static let bannerTimeout: Duration = .seconds(60)

  // MARK: - Offering

  /// Why `owner` can't be offered another transfer now, or nil if they can: as many as they can
  /// have, as one person, or from one address, or as everyone together can.
  func offerRefusal(for owner: Int) -> String? {
    guard let session = self.sessions[owner] else {
      return "This server has too many transfers waiting. Try again later."
    }
    let person = session.person
    if self.offers.values.count(where: { $0.person == person }) >= Self.maxOffersPerPerson {
      return "You have as many transfers waiting as this server allows. Try again once some are done."
    }
    if !session.connection.isLoopback {
      for (key, share) in HotlineServerGate.counted(session.connection.address) {
        let theirs = self.offers.values.count { HotlineServerGate.counted($0.address).contains { $0.key == key } }
        if theirs >= Self.maxOffersPerAddress.multipliedSaturated(by: share) {
          return "You have as many transfers waiting as this server allows. Try again once some are done."
        }
      }
    }
    if self.offers.count >= Self.maxOffers {
      return "This server has too many transfers waiting. Try again later."
    }
    return nil
  }

  /// Offers `kind` to whoever's connection `owner` is, giving back the reference number it's
  /// fetched by, or nil when they've gone, or have as many as there can be. A download waits in
  /// line for its turn, if it can't go now, which its offer's place says.
  func offer(_ kind: Offer.Kind, to owner: Int) -> UInt32? {
    guard let session = self.sessions[owner] else {
      return nil
    }
    if case .banner = kind {
      let banners = self.offers.filter { offer in
        guard offer.value.owner == owner, case .banner = offer.value.kind else { return false }
        return true
      }
      for (reference, _) in banners.sorted(by: { $0.value.order < $1.value.order }).prefix(max(0, banners.count - Self.maxBannerOffers + 1)) {
        // A banner's isn't in the activity, so it's no matter why.
        self.dropOffer(reference, because: .withdrawn)
      }
      guard self.offers.count < Self.maxOffers else {
        return nil
      }
    } else if self.offerRefusal(for: owner) != nil {
      return nil
    }
    var reference: UInt32
    repeat {
      // Never small, as the 1.9 client reads them back as numbers, and never a number in use.
      reference = UInt32.random(in: 0x10000...UInt32.max)
    } while self.offers[reference] != nil
    self.nextOfferOrder += 1
    let isDownload = switch kind {
    case .download, .folderDownload: true
    default: false
    }
    let state: Offer.State = isDownload ? .waiting(place: 0) : .ready(until: .now + Self.readyFor)
    var offered = Offer(kind: kind, owner: owner, person: session.person, address: session.connection.address, state: state, order: self.nextOfferOrder)
    // Noted as it's asked for, and kept up to date until it ends, however it does.
    if let transfer = Self.transfer(of: kind) {
      offered.activityID = self.activity.begin(self.entry(offered.isUpload ? .uploaded : .downloaded, about: session, detail: transfer.detail))
    }
    self.offers[reference] = offered
    self.gate.expect(session.connection.address)
    if isDownload {
      // Whoever asked is told where it is in line by the reply.
      self.moveLine(quietly: reference)
    }
    return reference
  }

  /// What the activity keeps of a download or upload as it's asked for, or nil for a banner.
  static func transfer(of kind: Offer.Kind) -> HotlineServerActivity.Transfer? {
    switch kind {
    case .banner:
      nil
    case .download(let download):
      HotlineServerActivity.Transfer(path: download.shownPath, size: download.fileSize, isPreview: download.isPreview)
    case .upload(let upload):
      HotlineServerActivity.Transfer(path: upload.shownPath, size: upload.size)
    case .folderDownload(let download):
      HotlineServerActivity.Transfer(path: download.shownPath, size: download.size, isFolder: true)
    case .folderUpload(let upload):
      HotlineServerActivity.Transfer(path: upload.shownPath, size: upload.size, isFolder: true)
    }
  }

  /// Takes back an offer, ending its transfer if it's going, and letting a connection waiting
  /// for its turn know it won't come, and notes in its activity how it ended, and by whom, if not
  /// whoever it was for. The line moves on by itself only when `moveLine` is called.
  func dropOffer(_ reference: UInt32, because status: HotlineServerActivity.Transfer.Status, by actor: HotlineServerVisitor.ID? = nil) {
    guard let offer = self.offers.removeValue(forKey: reference) else {
      return
    }
    self.gate.unexpect(offer.address)
    if let parked = self.parked.removeValue(forKey: reference) {
      parked.resume(returning: false)
    }
    var done: Int64?
    if case .running(let id) = offer.state {
      done = self.running[id]?.progress.done
      self.endTransfer(id)
    }
    self.endActivity(of: offer, because: status, done: done, by: actor)
  }

  /// Notes how a download or upload ended, and how much of it went, if any did.
  private func endActivity(of offer: Offer, because status: HotlineServerActivity.Transfer.Status, done: Int64?, by actor: HotlineServerVisitor.ID? = nil) {
    guard let activityID = offer.activityID else {
      return
    }
    self.activity.end(activityID) { entry in
      entry.changeTransfer { transfer in
        transfer.status = status
        if let done {
          transfer.done = done
        }
      }
      if let actor {
        entry.actor = actor
      }
    }
  }

  /// Ends the transfer going over connection `id`: its connection's closed, and whatever it's
  /// waiting on, as its turn to go no faster than it's allowed, is given up.
  func endTransfer(_ id: Int) {
    self.transferTasks[id]?.cancel()
    if let socket = self.transferSockets[id] {
      HotlineServerWork.task {
        await socket.forceClose()
      }
    }
  }

  /// Takes back everything offered to someone who's left, ending their transfers, and lets
  /// others' downloads take their places.
  func dropOffers(of owner: Int) {
    let theirs = self.offers.filter { $0.value.owner == owner }.map(\.key)
    for reference in theirs {
      self.dropOffer(reference, because: .left)
    }
    self.forgetUnusedRates()
    if !theirs.isEmpty {
      self.moveLine()
    }
  }

  /// Takes back everything, as the server stops.
  func dropAllOffers() {
    for parked in self.parked.values {
      parked.resume(returning: false)
    }
    self.parked.removeAll()
    for offer in self.offers.values {
      var done: Int64?
      if case .running(let id) = offer.state {
        done = self.running[id]?.progress.done
      }
      self.endActivity(of: offer, because: .serverStopped, done: done)
    }
    self.offers.removeAll()
    self.transferEndings.removeAll()
    self.personRates.removeAll()
  }

  /// Takes back offers whose turn came and went without anyone connecting for them.
  func dropExpiredOffers(now: ContinuousClock.Instant = .now) {
    let expired = self.offers.filter { offer in
      guard case .ready(let until) = offer.value.state else { return false }
      return until <= now
    }.map(\.key)
    for reference in expired {
      self.dropOffer(reference, because: .expired)
    }
    if !expired.isEmpty {
      self.moveLine()
    }
  }

  /// Takes back every download and upload, keeping banners, as when what's shared changes.
  func dropFileOffers(where ends: (Offer) -> Bool = { _ in true }) {
    let ending = self.offers.filter { offer in
      if case .banner = offer.value.kind {
        return false
      }
      return ends(offer.value)
    }.map(\.key)
    for reference in ending {
      self.dropOffer(reference, because: .unshared)
    }
    if !ending.isEmpty {
      self.moveLine()
    }
  }

  /// Takes new speed limits, which transfers going now keep to from then on.
  func updateRates() {
    let files = self.configuration.files
    self.downloadsRate.set(bytesPerSecond: files.downloads.bytesPerSecond)
    self.uploadsRate.set(bytesPerSecond: files.uploads.bytesPerSecond)
    for rates in self.personRates.values {
      rates.downloads.set(bytesPerSecond: files.downloads.bytesPerSecondPerPerson)
      rates.uploads.set(bytesPerSecond: files.uploads.bytesPerSecondPerPerson)
    }
  }

  /// Takes a change to how files are shared. With them no longer shared, every download and
  /// upload ends. More room in the line lets more downloads go.
  func filesChanged(from old: HotlineServerConfiguration.Files) {
    let files = self.configuration.files
    if !files.isOn {
      self.dropFileOffers()
    }
    self.indexSharedFolder()
    if old.downloads != files.downloads {
      self.moveLine()
    }
  }

  // MARK: - The Line

  /// Lets downloads go as there's room for them, in the order they were asked for, skipping anyone
  /// who has as many going as one person can, so one person's many don't hold up everyone else.
  /// Whoever's still waiting is told their place when it changes, and whoever's turn it is, that
  /// it's come, as classic clients wait to hear, apart from `quiet`, whose reply says.
  func moveLine(quietly quiet: UInt32? = nil) {
    let limits = self.configuration.files.downloads
    var going = 0
    var goingFor: [String: Int] = [:]
    for offer in self.offers.values where offer.isDownload && !offer.isWaiting {
      going += 1
      goingFor[offer.person, default: 0] += 1
    }
    let waiting = self.offers.filter { $0.value.isDownload && $0.value.isWaiting }.sorted { $0.value.order < $1.value.order }
    var place = 0
    for (reference, offer) in waiting {
      let theirs = goingFor[offer.person, default: 0]
      if (limits.atOnce == 0 || going < limits.atOnce) && (limits.atOncePerPerson == 0 || theirs < limits.atOncePerPerson) {
        going += 1
        goingFor[offer.person] = theirs + 1
        self.offers[reference]?.state = .ready(until: .now + Self.readyFor)
        if let parked = self.parked.removeValue(forKey: reference) {
          parked.resume(returning: true)
        }
        if reference != quiet {
          self.tellPlace(0, of: reference, to: offer.owner)
        }
      } else {
        place += 1
        if offer.place != place {
          self.offers[reference]?.state = .waiting(place: place)
          if reference != quiet {
            self.tellPlace(place, of: reference, to: offer.owner)
          }
        }
      }
    }
  }

  /// Tells someone where their download is in line, or that its turn has come, at 0.
  private func tellPlace(_ place: Int, of reference: UInt32, to owner: Int) {
    guard let session = self.sessions[owner] else {
      return
    }
    var notice = self.newTransaction(.downloadInfo)
    notice.setFieldUInt32(type: .referenceNumber, val: reference)
    notice.setFieldUInt16(type: .waitingCount, val: UInt16(clamping: place))
    self.send(notice, to: session)
  }

  /// 214: a download that's waiting, or whose turn has come, isn't wanted any more. It's always
  /// answered without an error, as classic servers do, whatever there was.
  func killDownload(_ request: HotlineTransaction, from id: Int) {
    if let reference = request.getField(type: .referenceNumber)?.getUInt32(),
       let offer = self.offers[reference], offer.owner == id, offer.isDownload {
      if case .running = offer.state {
        // Under way, it's ended by hanging up.
      } else {
        self.dropOffer(reference, because: .withdrawn)
        self.moveLine()
      }
    }
    self.reply(to: request, in: id)
  }

  // MARK: - Transfer Connections

  /// Takes a connection to the transfer port, which starts by saying which offer it's for, and
  /// how much it's sending, for an upload. It's served if it's from where the offer was made to,
  /// once it's the offer's turn, which it waits for, if it's early. `encrypted` is whether it came
  /// to the encrypted transfer port.
  func acceptTransfer(_ socket: NetSocket, encrypted: Bool) {
    let address = self.addressing(socket.remoteEndpoint)
    let timeout = self.configuration.limits.handshakeTimeout
    // As long as any piece of a download has to go, for the last of one to arrive.
    let arriving = self.configuration.limits.transferTimeout
    let gate = self.gate
    let id = self.nextTransferID
    self.nextTransferID += 1
    self.transferSockets[id] = socket
    // It was counted as on its way when it was let in, and it's here.
    gate.handedOver(address)
    self.transferTasks[id] = HotlineServerWork.task {
      // Why it couldn't be done, when it was the transfer, not its connection.
      var failure: HotlineServerActivity.Transfer.Status?
      do {
        let header = try await Self.within(timeout) {
          try await socket.read(16)
        }
        guard header.prefix(4) == Data("HTXF".utf8),
              let reference = header.read(UInt32.self, at: 4, endian: .big),
              let size = header.read(UInt32.self, at: 8, endian: .big) else {
          gate.claimFailed(address)
          throw CancellationError()
        }
        // A folder download says, as it connects, that it's ready for the first thing in it.
        if await self.offers[reference]?.isFolderDownload == true {
          _ = try await Self.within(timeout) {
            try await socket.read(2)
          }
        }
        switch await self.claim(reference, from: address, connection: id, socket: socket) {
        case .claimed(let offer):
          try await self.serve(offer, size: size, over: socket, connection: id)
          // Over TLS, Network can end a connection before the last of a download has gone, so it
          // waits for them to close, as clients do once they have it all. Otherwise it ends at
          // once, as classic servers do, which clients that read until then count on.
          if encrypted, !offer.isUpload {
            await Self.waitForClose(of: socket, within: arriving)
          }
        case .unknown:
          // Nothing it could be for, as when references are being guessed.
          gate.claimFailed(address)
        case .gone:
          break
        }
      } catch HotlineServerShareFailure.noRoom {
        failure = .noRoom
      } catch is HotlineServerShareFailure {
        failure = .failed
      } catch is HotlineServerTransferFailure {
        failure = .failed
      } catch {
        // They hung up, or never said which, or took too long, which ends it any of those ways.
      }
      await socket.close()
      gate.closedTransfer(address)
      await self.transferEnded(id, failure: failure)
    }
  }

  /// Waits for a client that's been sent everything to close the connection, as it does once it's
  /// all arrived, for up to `duration`, dropping anything it sends meanwhile. Stopping the server,
  /// or ending the transfer, still cuts it off at once.
  static func waitForClose(of socket: NetSocket, within duration: Duration) async {
    _ = try? await Self.within(duration) {
      while true {
        _ = try await socket.read(upTo: 64 * 1024)
      }
    }
  }

  /// What a transfer connection's reference turned out to be for.
  private enum Claim {
    /// The offer, which is going over it now.
    case claimed(Offer)
    /// Nothing offered to where it's from, or something already going.
    case unknown
    /// An offer that went while it waited its turn.
    case gone
  }

  /// The offer `reference` names, for the transfer connection `id` from `address`, once it's its
  /// turn, or nil if there's none from there, or it's taken, or gone, or they hang up while they
  /// wait, which gives up their place. It's going, over that connection, from then.
  private func claim(_ reference: UInt32, from address: String, connection id: Int, socket: NetSocket) async -> Claim {
    guard let offer = self.offers[reference], HotlineServerGate.isSameMachine(offer.address, address) else {
      return .unknown
    }
    switch offer.state {
    case .running:
      return .unknown
    case .ready(let until):
      guard until > .now else {
        self.dropOffer(reference, because: .expired)
        self.moveLine()
        return .gone
      }
    case .waiting:
      guard self.parked[reference] == nil else {
        return .unknown
      }
      // Nothing more comes from a client before its turn, so anything coming means it's gone.
      let watch = HotlineServerWork.task { [weak self] in
        do {
          _ = try await socket.read(upTo: 1)
        } catch is CancellationError {
          return
        } catch {}
        await self?.gaveUp(reference)
      }
      let turn = await withCheckedContinuation { continuation in
        self.parked[reference] = continuation
      }
      watch.cancel()
      guard turn, let ready = self.offers[reference], case .ready = ready.state else {
        return .gone
      }
    }
    self.offers[reference]?.state = .running(id)
    guard let running = self.offers[reference] else {
      return .gone
    }
    return .claimed(running)
  }

  /// A connection waiting for its offer's turn that hung up, giving up its place.
  private func gaveUp(_ reference: UInt32) {
    guard let parked = self.parked.removeValue(forKey: reference) else {
      return
    }
    parked.resume(returning: false)
    self.dropOffer(reference, because: .withdrawn)
    self.moveLine()
  }

  /// A transfer connection that's ended. What it was for goes, noted as ended however it was, as
  /// it hadn't already finished, and the next in line can go.
  ///
  /// - Parameter failure: Why it couldn't be done, when it was the transfer, not its connection.
  func transferEnded(_ id: Int, failure: HotlineServerActivity.Transfer.Status? = nil) {
    self.transferSockets[id] = nil
    self.transferTasks[id] = nil
    let ending = self.transferEndings.removeValue(forKey: id)
    if let reference = self.offers.first(where: { $0.value.state == .running(id) })?.key {
      self.dropOffer(reference, because: ending?.status ?? failure ?? .stopped, by: ending?.actor)
      self.moveLine()
    }
    self.running[id] = nil
    self.forgetUnusedRates()
  }

  /// Ends transfers that have been stuck, sending or taking in, for longer than they can be.
  func endStuckTransfers(now: ContinuousClock.Instant = .now) {
    for (id, running) in self.running where running.deadline.hasPassed(at: now) {
      self.transferEndings[id] = TransferEnding(status: .timedOut)
      self.endTransfer(id)
    }
  }

  /// Lets go of how fast people can go, for anyone with nothing going.
  func forgetUnusedRates() {
    let going = Set(self.offers.values.map(\.person))
    self.personRates = self.personRates.filter { going.contains($0.key) }
  }

  /// What a transfer that's starting needs, taken from the server as it starts: the shared
  /// folder, who it's for, as they are now, and how fast it can go.
  struct Job: Sendable {
    let share: HotlineServerShare
    let asker: HotlineServerShare.Asker
    let rates: [HotlineServerRate]
    let deadline: HotlineServerDeadline
    let progress: HotlineServerProgress
    let timeout: Duration
    /// Its entry in the activity, to note it finished in.
    let activityID: Int64?
    let isUpload: Bool

    var chunkSize: Int {
      HotlineServerRate.chunkSize(for: self.rates)
    }
  }

  /// Starts a download or upload going, over transfer connection `id`, giving what it needs, or
  /// nil if whoever it's for has gone, or files aren't shared now.
  func start(_ offer: Offer, connection id: Int) -> Job? {
    guard let session = self.sessions[offer.owner], let share = self.files else {
      return nil
    }
    let direction: HotlineServerTransfer.Direction = offer.isUpload ? .upload : .download
    let path: String
    let size: Int64
    switch offer.kind {
    case .banner:
      return nil
    case .download(let download):
      (path, size) = (download.shownPath, download.size)
    case .upload(let upload):
      (path, size) = (upload.shownPath, upload.size)
    case .folderDownload(let download):
      (path, size) = (download.shownPath, download.size)
    case .folderUpload(let upload):
      (path, size) = (upload.shownPath, upload.size)
    }
    let personRates = self.rates(for: offer.person)
    let job = Job(
      share: share,
      asker: self.asker(session),
      rates: direction == .upload ? [personRates.uploads, self.uploadsRate] : [personRates.downloads, self.downloadsRate],
      deadline: HotlineServerDeadline(),
      progress: HotlineServerProgress(),
      timeout: self.configuration.limits.transferTimeout,
      activityID: offer.activityID,
      isUpload: direction == .upload
    )
    if let activityID = offer.activityID {
      self.activity.change(activityID) { entry in
        entry.changeTransfer { $0.status = .going }
      }
    }
    let transfer = HotlineServerTransfer(
      id: id, direction: direction, path: path, isFolder: offer.isFolder,
      personID: session.userID, personName: session.name, size: size
    )
    self.running[id] = Running(transfer: transfer, progress: job.progress, deadline: job.deadline)
    return job
  }

  /// How fast `person` can go each way, kept while they've anything going.
  func rates(for person: String) -> (downloads: HotlineServerRate, uploads: HotlineServerRate) {
    if let rates = self.personRates[person] {
      return rates
    }
    let rates = (
      downloads: HotlineServerRate(bytesPerSecond: self.configuration.files.downloads.bytesPerSecondPerPerson),
      uploads: HotlineServerRate(bytesPerSecond: self.configuration.files.uploads.bytesPerSecondPerPerson)
    )
    self.personRates[person] = rates
    return rates
  }

  /// Sends a banner no faster than downloads go, in pieces, as everyone's sent the next one at
  /// once as banners change in turn, which would otherwise take all of the Mac's upload. Each
  /// piece has to go within `bannerTimeout`, apart from waiting its turn, so a client that's
  /// stopped reading is let go. With no limit, it goes at once.
  private nonisolated func sendBanner(_ data: Data, over socket: NetSocket, within rates: [HotlineServerRate]) async throws {
    guard rates.contains(where: { $0.bytesPerSecond > 0 }) else {
      try await Self.write(data, to: socket, within: Self.bannerTimeout)
      return
    }
    let size = HotlineServerRate.chunkSize(for: rates)
    var start = data.startIndex
    while start < data.endIndex {
      let end = data.index(start, offsetBy: size, limitedBy: data.endIndex) ?? data.endIndex
      for rate in rates {
        try await rate.take(end - start)
      }
      try await Self.write(data[start..<end], to: socket, within: Self.bannerTimeout)
      start = end
    }
  }

  /// Serves a transfer connection what it's come for, off the server's actor.
  private nonisolated func serve(_ offer: Offer, size: UInt32, over socket: NetSocket, connection id: Int) async throws {
    switch offer.kind {
    case .banner(let data):
      let rates = await self.rates(for: offer.person).downloads
      try await self.sendBanner(data, over: socket, within: [rates, self.downloadsRate])
      self.statistics.sent(data.count)
    case .download(let download):
      guard let job = await self.start(offer, connection: id) else {
        return
      }
      let sent = try await self.send(download, for: job, over: socket)
      self.finished(job, path: sent.shownPath, bytes: sent.bytes)
    case .upload(let upload):
      guard let job = await self.start(offer, connection: id) else {
        return
      }
      let taken = try await self.receive(upload, size: size, for: job, over: socket)
      self.finished(job, path: taken.shownPath, bytes: taken.bytes)
    case .folderDownload(let folder):
      guard let job = await self.start(offer, connection: id) else {
        return
      }
      let sent = try await self.sendFolder(folder, for: job, over: socket)
      self.finished(job, path: sent.shownPath, bytes: sent.bytes, counted: false)
    case .folderUpload(let folder):
      guard let job = await self.start(offer, connection: id) else {
        return
      }
      let taken = try await self.receiveFolder(folder, for: job, over: socket)
      self.finished(job, path: taken.shownPath, bytes: taken.bytes, counted: false)
    }
  }

  /// Notes that a download or upload finished, where it is now, and how much went, counting it,
  /// unless it's a folder, whose files are counted as each goes.
  private nonisolated func finished(_ job: Job, path: String, bytes: Int64, counted: Bool = true) {
    if counted {
      self.statistics.count(job.isUpload ? \.uploads : \.downloads)
    }
    guard let activityID = job.activityID else {
      return
    }
    self.activity.end(activityID) { entry in
      entry.changeTransfer { transfer in
        transfer.path = path
        transfer.done = bytes
        transfer.status = .finished
      }
    }
  }

  // MARK: - For the App

  /// The downloads and uploads going now, the first to start first.
  public func transfers() -> [HotlineServerTransfer] {
    self.running.values.map { running in
      var transfer = running.transfer
      transfer.done = running.progress.done
      return transfer
    }.sorted { $0.started < $1.started }
  }

  // MARK: - In Someone's Info

  /// What someone's downloading, waiting to, and uploading, for their info, the first they asked
  /// for first, each by where it is in the shared folder, and how far it's come. For someone who
  /// can't see into drop boxes, what's in one is only shown as being in it.
  func transferLines(for owner: Int, seesInsideDropBoxes: Bool) -> [String] {
    var downloading: [String] = []
    var waiting: [String] = []
    var uploading: [String] = []
    for offer in self.offers.values.filter({ $0.owner == owner }).sorted(by: { $0.order < $1.order }) {
      // Where it is, and how big: what's sent in all, and its size as it's shown.
      let it: (path: String, total: Int64, size: Int64, notes: String)
      switch offer.kind {
      case .banner:
        continue
      case .download(let download):
        it = (download.shownPath, download.size, download.fileSize, download.isPreview ? " (preview)" : "")
      case .upload(let upload):
        it = (upload.shownPath, upload.size, upload.size, "")
      case .folderDownload(let folder):
        it = (folder.shownPath, folder.size, folder.size, " (folder)")
      case .folderUpload(let folder):
        it = (folder.shownPath, folder.size, folder.size, " (folder)")
      }
      let shown = "  " + Self.shownTransferPath(it.path, seesInsideDropBoxes: seesInsideDropBoxes) + it.notes
      let line: String
      switch offer.state {
      case .waiting(let place):
        waiting.append(shown + (place > 0 ? ", \(Self.ordinal(place)) in line" : ""))
        continue
      case .ready:
        line = shown + ", starting"
      case .running(let id):
        line = shown + ", " + Self.howFar(self.running[id]?.progress.done ?? 0, of: it.total, size: it.size)
      }
      if offer.isUpload {
        uploading.append(line)
      } else {
        downloading.append(line)
      }
    }
    var lines: [String] = []
    for (title, items) in [("Downloading:", downloading), ("Waiting to download:", waiting), ("Uploading:", uploading)] where !items.isEmpty {
      lines.append("")
      lines.append(title)
      lines += items
    }
    return lines
  }

  /// The most of a path shown in someone's info, its end, where its name is.
  static let shownTransferPathLength = 100

  /// A transfer's path as someone's info shows it: as far as the first drop box on it, for someone
  /// who can't see into them, and no longer than `shownTransferPathLength`.
  static func shownTransferPath(_ path: String, seesInsideDropBoxes: Bool) -> String {
    var shown = path
    // Names can have "/" in them, so this can stop short, but never goes past a drop box.
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    if !seesInsideDropBoxes, let box = parts.firstIndex(where: { HotlineServerShare.isDropBox(String($0)) }), box < parts.count - 1 {
      shown = parts[...box].joined(separator: "/") + "/…"
    }
    guard shown.count > Self.shownTransferPathLength else {
      return shown
    }
    return "…" + shown.suffix(Self.shownTransferPathLength - 1)
  }

  /// How far a transfer's come: the part of all of it, and its size, or, with no size, how much.
  static func howFar(_ done: Int64, of total: Int64, size: Int64) -> String {
    guard total > 0 else {
      return ByteCountFormatter.string(fromByteCount: done, countStyle: .file) + " so far"
    }
    let percent = min(100, max(0, done * 100 / total))
    return "\(percent)% of " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
  }

  /// A place in line, in English, as the rest of someone's info is: "1st", "2nd", "11th".
  static func ordinal(_ place: Int) -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .ordinal
    formatter.locale = Locale(identifier: "en_US")
    return formatter.string(from: NSNumber(value: place)) ?? "\(place)"
  }

  /// Ends a download or upload, as its host can. An upload's kept to be picked up again.
  public func cancelTransfer(_ id: Int) async {
    guard self.running[id] != nil else {
      return
    }
    self.transferEndings[id] = TransferEnding(status: .cancelled, actor: HotlineServerVisitor.host)
    self.endTransfer(id)
  }

  // MARK: - Banners

  /// The banner showing now, or nil while there's none, or it's turned off.
  var currentBanner: HotlineServerBannerImage? {
    guard self.configuration.showsBanner, !self.banners.isEmpty else {
      return nil
    }
    return self.banners[self.bannerIndex % self.banners.count]
  }

  /// Takes the server's banners, as they've been made ready to send, changing from one to the
  /// next every `interval` when there are several. Everyone's told when the one showing changes.
  public func setBanners(_ banners: [HotlineServerBannerImage], changeEvery interval: Duration?) {
    let before = self.currentBanner?.id
    self.banners = banners
    self.bannerInterval = interval
    if self.bannerIndex >= banners.count {
      self.bannerIndex = 0
    }
    self.restartBannerRotation()
    if self.status.isRunning, self.currentBanner?.id != before {
      self.announceBanner(to: self.activeSessions())
    }
  }

  func restartBannerRotation() {
    self.bannerRotation?.cancel()
    self.bannerRotation = nil
    guard self.status.isRunning, self.configuration.showsBanner, self.banners.count > 1, let interval = self.bannerInterval, interval > .zero else {
      return
    }
    self.bannerRotation = HotlineServerWork.task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: interval)
        guard !Task.isCancelled else {
          return
        }
        await self?.showNextBanner()
      }
    }
  }

  private func showNextBanner() {
    guard self.banners.count > 1 else {
      return
    }
    self.bannerIndex = Self.nextBanner(after: self.bannerIndex, of: self.banners.count, order: self.configuration.bannerOrder)
    self.announceBanner(to: self.activeSessions())
  }

  /// Which of `count` banners comes after the one at `index`: the next, in order, or any other at
  /// random, so the same one never shows twice running.
  static func nextBanner(after index: Int, of count: Int, order: HotlineServerConfiguration.BannerOrder) -> Int {
    guard count > 1 else {
      return 0
    }
    let current = index % count
    switch order {
    case .inOrder:
      return (current + 1) % count
    case .random:
      let other = Int.random(in: 0..<(count - 1))
      return other >= current ? other + 1 : other
    }
  }

  /// Tells people there's a banner to download, saying what kind. Hotline's client and classic
  /// ones both download it then.
  func announceBanner(to sessions: [Session]) {
    guard let banner = self.currentBanner else {
      return
    }
    self.announceBanner(banner.kind, to: sessions)
  }

  private func announceBanner(_ kind: HotlineServerBannerImage.Kind, to sessions: [Session]) {
    for session in sessions {
      var notice = self.newTransaction(.serverBanner)
      notice.setFieldUInt32(type: .serverBannerType, val: kind.typeCode)
      self.send(notice, to: session)
    }
  }

  /// Turns the banner on or off for everyone on: they're told there's one to download, or, when
  /// there's none now, those who'll ask and take "no banner" to mean none are told to look again.
  /// Classic clients show an error then, so theirs goes when they next connect.
  func bannerTurned(on: Bool, was old: HotlineServerBannerImage?) {
    self.restartBannerRotation()
    if on {
      self.announceBanner(to: self.activeSessions())
    } else if let old {
      self.announceBanner(old.kind, to: self.activeSessions().filter { $0.clientVersion < 150 })
    }
  }

  /// Offers the banner showing now, which clients ask for as they log in.
  func offerBanner(_ request: HotlineTransaction, from id: Int) {
    guard self.sessions[id] != nil, let banner = self.currentBanner else {
      self.replyError(to: request, in: id, "This server has no banner.")
      return
    }
    guard let reference = self.offer(.banner(banner.data), to: id) else {
      return
    }
    self.reply(to: request, in: id) { reply, _ in
      reply.setFieldUInt32(type: .referenceNumber, val: reference)
      reply.setFieldUInt32(type: .transferSize, val: UInt32(banner.data.count))
    }
  }
}
#endif
