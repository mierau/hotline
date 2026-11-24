#if os(macOS)
import Foundation
import NetSocket

extension HotlineServer {
  /// A download offered to someone, waiting for them to connect to the transfer port for it.
  struct PendingTransfer: Sendable {
    let data: Data
    /// Only whoever it was offered to can take it.
    let address: String
    let expires: ContinuousClock.Instant
  }

  // MARK: - Transfers

  /// Takes a connection to the transfer port, which starts by saying which download it's for,
  /// and sends it, if it was offered to that address and hasn't run out. It counts as one of that
  /// address's connections until it's done.
  func acceptTransfer(_ socket: NetSocket) {
    let address = self.addressing(socket.remoteEndpoint)
    let timeout = self.configuration.limits.handshakeTimeout
    let gate = self.gate
    gate.opened(address)
    let id = self.nextTransferID
    self.nextTransferID += 1
    self.transferSockets[id] = socket
    HotlineServerWork.task {
      do {
        let header = try await Self.within(timeout) {
          try await socket.read(16)
        }
        if header.prefix(4) == Data("HTXF".utf8),
           let reference = header.read(UInt32.self, at: 4, endian: .big),
           let transfer = await self.takeTransfer(reference, from: address) {
          // A banner's small, so one that takes longer than this is going nowhere.
          try await Self.write(transfer.data, to: socket, within: Self.transferTimeout)
          self.statistics.sent(transfer.data.count)
        }
      } catch {
        // They hung up, or never said which, or took too long, which ends it either way.
      }
      await socket.close()
      gate.closed(address)
      await self.transferEnded(id)
    }
  }

  private func transferEnded(_ id: Int) {
    self.transferSockets[id] = nil
  }

  /// How long sending what's offered can take.
  static let transferTimeout: Duration = .seconds(60)
  /// Downloads offered to one address and not yet taken. A client only ever needs one or two.
  static let maxPendingTransfersPerAddress = 4

  /// Offers `data` to whoever's at `address`, giving back the reference number they fetch it with.
  /// An address that keeps asking without taking them loses the oldest.
  func offer(_ data: Data, to address: String) -> UInt32 {
    let theirs = self.pendingTransfers.filter { $0.value.address == address }
    if theirs.count >= Self.maxPendingTransfersPerAddress {
      for (reference, _) in theirs.sorted(by: { $0.value.expires < $1.value.expires }).prefix(theirs.count - Self.maxPendingTransfersPerAddress + 1) {
        self.pendingTransfers[reference] = nil
      }
    }
    var reference: UInt32
    repeat {
      reference = UInt32.random(in: 1...UInt32.max)
    } while self.pendingTransfers[reference] != nil
    self.pendingTransfers[reference] = PendingTransfer(data: data, address: address, expires: .now + .seconds(60))
    return reference
  }

  private func takeTransfer(_ reference: UInt32, from address: String) -> PendingTransfer? {
    guard let transfer = self.pendingTransfers[reference], transfer.address == address else {
      return nil
    }
    self.pendingTransfers[reference] = nil
    return transfer.expires > .now ? transfer : nil
  }

  // MARK: - Banners

  /// The banner showing now, if there are any.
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
    guard let session = self.sessions[id], let banner = self.currentBanner else {
      self.replyError(to: request, in: id, "This server has no banner.")
      return
    }
    let reference = self.offer(banner.data, to: session.connection.address)
    self.reply(to: request, in: id) { reply, _ in
      reply.setFieldUInt32(type: .referenceNumber, val: reference)
      reply.setFieldUInt32(type: .transferSize, val: UInt32(banner.data.count))
    }
  }
}
#endif
