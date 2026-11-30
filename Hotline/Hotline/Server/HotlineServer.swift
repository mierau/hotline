#if os(macOS)
import Foundation
import Network
import NetSocket
import os
import Security

/// A Hotline server: it listens, lets people log in, and passes chat and messages between them.
///
/// The server keeps everything about the people connected to it, so there's one place that's
/// always right. Each connection only reads what its client sends, which the server handles one
/// transaction at a time for that client, and writes what the server queues for it.
public actor HotlineServer {
  /// Its own queue, which everything the server does runs on, apart from the app's threads.
  nonisolated let queue = DispatchSerialQueue(label: "Hotline Server", qos: .utility)
  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    self.queue.asUnownedSerialExecutor()
  }

  /// The version it says it is: 1.9, which tells clients it has agreements and keep-alives.
  public static let version: UInt16 = 190
  /// What it says it does beyond classic servers, which share its version.
  public static let features: HotlineServerFeatures = [.banLengths]

  /// Why it couldn't start.
  public enum StartFailure: Error, Equatable {
    /// Another app's listening on the port.
    case portInUse(UInt16)
    case cannotListen(UInt16, String)
  }

  /// What's happening, for whatever shows it. The newest 1,000 events wait if nothing's reading.
  public nonisolated let events: AsyncStream<HotlineServerEvent>
  nonisolated let eventSink: AsyncStream<HotlineServerEvent>.Continuation
  let logger = Logger(subsystem: "Hotline", category: "Server")

  public private(set) var configuration: HotlineServerConfiguration
  public let database: HotlineServerDatabase
  var identity: HotlineServerTLSIdentity?
  public private(set) var status = HotlineServerStatus()

  private var listeners: [NetSocket.Listener] = []
  private var listenerTasks: [Task<Void, Never>] = []

  /// What a port is for.
  private enum Role: Sendable {
    case people(HotlineServerConnection.Door)
    case transfers(encrypted: Bool)
  }

  /// Downloads and uploads offered, by reference number: waiting in line, ready, or going.
  var offers: [UInt32: Offer] = [:]
  var nextOfferOrder = 0
  /// Transfer connections that came for a download before its turn, waiting for it.
  var parked: [UInt32: CheckedContinuation<Bool, Never>] = [:]
  /// Downloads and uploads going, by transfer connection.
  var running: [Int: Running] = [:]
  /// Why transfers being ended are ending, as the host cancelled them, or they got stuck, by
  /// transfer connection, for their activity, once their connections close.
  var transferEndings: [Int: TransferEnding] = [:]
  /// What each person has posted lately, to the board and the news, however they're connected.
  var posting: [String: Posting] = [:]
  /// How fast downloads and uploads can go, in all, and for each person, by connection.
  let downloadsRate: HotlineServerRate
  let uploadsRate: HotlineServerRate
  var personRates: [String: (downloads: HotlineServerRate, uploads: HotlineServerRate)] = [:]
  /// What's serving each transfer connection, to stop when it ends early.
  var transferTasks: [Int: Task<Void, Never>] = [:]
  /// The folder files are shared from, once the app's handed one over. Whether they're shared at
  /// all is `configuration.files.isOn`.
  var sharedFolder: HotlineServerShare?
  var banners: [HotlineServerBannerImage] = []
  var bannerIndex = 0
  var bannerRotation: Task<Void, Never>?
  var bannerInterval: Duration?
  private var housekeeping: Task<Void, Never>?
  /// The board as it's sent, and topics' lists of articles, for each way people read them, kept
  /// until what they're made from changes, as everyone asks for the board as they come in, and
  /// for a topic's list as they open it. They go with the board's or the news's version, whether
  /// words are hidden, and this Mac's time zone, which dates are written in.
  var boardSent: (key: SentKey, bytes: [HotlineTextEncoding: Data])?
  var newsListsSent: (key: SentKey, lists: [NewsListKey: Data])?
  struct SentKey: Equatable {
    let version: Int
    let hidesWords: Bool
    let timeZone: String
  }
  struct NewsListKey: Hashable {
    let topic: Int64
    let encoding: HotlineTextEncoding
  }
  /// Housekeeping's rest between rounds, which something waiting to be written ends early.
  private var nap: Task<Void, Never>?
  /// When housekeeping last saw who's gone idle and what's expired, and last wrote how busy it's
  /// been.
  private var houseKeptAt: ContinuousClock.Instant?
  private var statisticsWrittenAt = ContinuousClock.now
  /// How feeds are fetched, which is over the internet, unless the app or a test says otherwise.
  var feedFetch: HotlineServerFeedFetch = HotlineServerFeeds.fetch
  /// What checks every feed while the server runs, each feed's check going now, by the feed, how
  /// many are going, and those waiting their turn.
  var feedChecking: Task<Void, Never>?
  var checkingFeeds: [Int64: Task<Result<Int, any Error>, Never>] = [:]
  var feedChecksGoing = 0
  var feedChecksWaiting: [CheckedContinuation<Void, Never>] = []
  private var activityPrunedAt: ContinuousClock.Instant?
  private var relistenedAt: ContinuousClock.Instant?
  let registrar: HotlineTrackerRegistrar
  private var isListedOnTrackers = false
  /// The ports people on the internet reach it on, when its router opened others than the ones
  /// it listens on, which trackers list it with.
  private var publicPorts = PublicPorts()
  /// Banned addresses, which are turned away when they log in.
  let banList = HotlineServerBanList()
  /// Bans kept only while it's on, until it stops, or for a while, as after flooding, which the
  /// database doesn't have, by numbers of their own, below zero.
  var bansForNow: [HotlineServerBan] = []
  var lastBanForNowID: Int64 = 0
  /// Which new connections are taken at all.
  let gate: HotlineServerGate
  /// What's happened, waiting to be written to the database.
  nonisolated var activity: HotlineServerActivityLog {
    self.database.activity
  }
  /// How busy it's been, counted and waiting to be written to the database.
  nonisolated var statistics: HotlineServerCounter {
    self.database.statistics
  }
  /// The address a connection's from, as it's known by for bans and limits.
  nonisolated let addressing: @Sendable (NWEndpoint) -> String

  /// Everyone connected, logged in or not, by connection.
  var sessions: [Int: Session] = [:]
  /// Who's logged in, by user ID.
  var userConnections: [UInt16: Int] = [:]
  var chats: [UInt32: PrivateChat] = [:]
  /// Failed logins by address group, and by IPv6 /48, for slowing down guessing.
  var failedLogins: [String: [ContinuousClock.Instant]] = [:]
  /// Transfer connections open, served or waiting their turn, to end when the server stops.
  var transferSockets: [Int: NetSocket] = [:]
  var nextTransferID = 1
  /// Starting, stopping and taking new settings, one at a time.
  private let lifecycle = HotlineServerTurns()
  /// Changes to accounts, one at a time.
  let accountChanges = HotlineServerTurns()
  /// One-time admin logins handed to this Mac's own Hotline, by password, with when they expire.
  var oneTimeLogins: [String: ContinuousClock.Instant] = [:]
  private var nextConnectionID = 1
  private var nextUserID: UInt16 = 1
  private var nextTransactionID: UInt32 = 1

  public init(configuration: HotlineServerConfiguration, database: HotlineServerDatabase, identity: HotlineServerTLSIdentity? = nil) {
    self.init(configuration: configuration, database: database, identity: identity, trackerTiming: (.seconds(300), .seconds(10)))
  }

  /// - Parameters:
  ///   - trackerTiming: How often trackers hear from it, and how long a change to its listing
  ///     settles before they're told, which tests shorten.
  ///   - addressing: The address a connection's from, which tests, all on this Mac, have be
  ///     others, to see what happens to people elsewhere.
  init(
    configuration: HotlineServerConfiguration,
    database: HotlineServerDatabase,
    identity: HotlineServerTLSIdentity?,
    trackerTiming: (interval: Duration, settle: Duration),
    addressing: @escaping @Sendable (NWEndpoint) -> String = { HotlineServerConnection.address(of: $0) }
  ) {
    self.configuration = configuration
    self.database = database
    self.identity = identity
    self.addressing = addressing
    self.gate = HotlineServerGate(limits: Self.gateLimits(configuration))
    self.downloadsRate = HotlineServerRate(bytesPerSecond: configuration.files.downloads.bytesPerSecond)
    self.uploadsRate = HotlineServerRate(bytesPerSecond: configuration.files.uploads.bytesPerSecond)
    let (events, eventSink) = AsyncStream.makeStream(of: HotlineServerEvent.self, bufferingPolicy: .bufferingNewest(1_000))
    (self.events, self.eventSink) = (events, eventSink)
    self.registrar = HotlineTrackerRegistrar(interval: trackerTiming.interval, settleTime: trackerTiming.settle) { id, result in
      eventSink.yield(.trackerUpdated(id: id, result: result))
    }
  }

  // MARK: - Starting and Stopping

  /// Starts listening, and returns once it is. Throws if a port can't be listened on, as when
  /// another app has it, and then nothing's left listening.
  public func start() async throws {
    try await self.lifecycle.take(isolation: self) {
      try await self.startNow()
    }
  }

  private func startNow() async throws {
    guard !self.status.isRunning else {
      return
    }
    try await self.prepareAccounts()
    try await self.loadBans()
    // Visits and transfers a run before never ended, as when Hotline quit without stopping it.
    try await self.database.endUnfinished()
    // Whatever a run before left counted, nothing's open yet.
    self.gate.reset()
    try await self.listen()
    // Housekeeping does what's due, then rests until more is, or until something's waiting to be
    // written, and then a moment more, for whatever comes with it.
    self.houseKeptAt = nil
    self.statisticsWrittenAt = .now
    self.activity.whenWaiting { [weak self] in
      HotlineServerWork.task {
        await self?.wakeHousekeeping()
      }
    }
    self.housekeeping = HotlineServerWork.task { [weak self] in
      while !Task.isCancelled {
        guard let wait = await self?.keepHouseDue(), let woken = await self?.rest(for: wait), !Task.isCancelled else {
          return
        }
        if woken {
          try? await Task.sleep(for: Self.gathering)
        }
      }
    }
    self.activity.note(HotlineServerActivity(kind: .started))
    self.log("Started on port \(self.status.port.map(String.init) ?? "?")" + (self.status.encryptedPort.map { ", encrypted on \($0)" } ?? ""))
    self.restartBannerRotation()
    self.startCheckingFeeds()
    self.indexSharedFolder()
    await self.updateTrackers()
  }

  /// What everyone connected is told as the server stops, unless its host says something else.
  public static let defaultStopMessage = "The server is shutting down."
  /// The most of what its host says that's sent, in bytes, as classic clients show no more.
  static let stopMessageLimit = 255
  /// How long stopping waits, at most, for everyone to have been sent why.
  static let goodbyeDeadline: Duration = .seconds(2)

  /// Stops everything at once: everyone connected is told why, as its host says, or with
  /// `defaultStopMessage` when that's nothing, and disconnected, and nothing more is taken until
  /// it starts again.
  public func stop(message: String = HotlineServer.defaultStopMessage) async {
    // Room for what tidying leaves out, but no more of it read than that, then cut at a whole
    // character, which in any client's encoding is no longer than in UTF-8.
    let tidied = HotlineServerText.text(message, limit: Self.stopMessageLimit * 4).trimmingCharacters(in: .whitespacesAndNewlines)
    let said = HotlineServerText.fitting(tidied, characters: .max, bytes: Self.stopMessageLimit)
    let message = said.isEmpty ? Self.defaultStopMessage : said
    await self.lifecycle.take(isolation: self) {
      await self.stopNow(message: message)
    }
  }

  private func stopNow(message: String) async {
    guard self.status.isRunning else {
      return
    }
    await self.stopListening()
    for task in self.transferTasks.values {
      task.cancel()
    }
    self.transferTasks.removeAll()
    for socket in self.transferSockets.values {
      await socket.forceClose()
    }
    self.transferSockets.removeAll()
    self.dropAllOffers()
    self.running.removeAll()
    // Waited for, so what it's writing is written before what's left is.
    let housekeeping = self.housekeeping
    self.housekeeping = nil
    self.activity.whenWaiting(nil)
    housekeeping?.cancel()
    await housekeeping?.value
    await self.registrar.stop()
    self.isListedOnTrackers = false
    self.bannerRotation?.cancel()
    self.bannerRotation = nil
    self.stopCheckingFeeds()
    self.sharedFolder?.stopIndexing()
    self.status = HotlineServerStatus()

    let leaving = Array(self.sessions.keys)
    var told: [HotlineServerConnection] = []
    for id in leaving {
      if let session = self.sessions[id] {
        var notice = self.newTransaction(.disconnectMessage)
        notice.setFieldText(type: .data, val: message, encoding: session.textEncoding)
        session.connection.send(notice)
        told.append(session.connection)
      }
      await self.end(id, notify: false, closeAtOnce: false)
    }
    // So it's only off once everyone's been sent why, which Hotline quitting straight after needs.
    await HotlineServerConnection.closed(told, within: Self.goodbyeDeadline)
    self.chats.removeAll()
    // Those until it stopped are over, though not what they kept out, until it starts again.
    self.bansForNow.removeAll { $0.expires == nil }
    self.eventSink.yield(.bansChanged)
    self.activity.note(HotlineServerActivity(kind: .stopped))
    await self.writeActivity()
    self.eventSink.yield(.stopped)
    self.log("Stopped")
  }

  /// Takes a new configuration. Most of it applies at once; a change of ports, encryption or
  /// where connections come from starts the listeners over, which doesn't disconnect anyone.
  public func update(_ configuration: HotlineServerConfiguration) async throws {
    try await self.lifecycle.take(isolation: self) {
      try await self.updateNow(configuration)
    }
  }

  private func updateNow(_ configuration: HotlineServerConfiguration) async throws {
    let old = self.configuration
    let banner = self.currentBanner
    self.configuration = configuration
    self.gate.update(Self.gateLimits(configuration))
    self.updateRates()
    guard self.status.isRunning else {
      return
    }
    if old.internet.isOn, !configuration.internet.isOn {
      await self.disconnectOutsiders()
    }
    self.filesChanged(from: old.files)
    if old.hidesOffensiveWords != configuration.hidesOffensiveWords {
      self.hidingWordsChanged()
    }
    if old.showsBanner != configuration.showsBanner {
      self.bannerTurned(on: configuration.showsBanner, was: banner)
    }
    if old.port != configuration.port || old.encryption != configuration.encryption || old.reach != configuration.reach {
      try await self.listenAgain()
    } else if old.name != configuration.name || old.advertisesOnNetwork != configuration.advertisesOnNetwork {
      self.listeners.first?.advertise(self.bonjourService(encryptedPort: self.status.encryptedPort))
    }
    await self.updateTrackers()
  }

  /// Takes a new identity for encrypted connections, as after a rename, and listens with it.
  public func update(identity: HotlineServerTLSIdentity?) async throws {
    try await self.lifecycle.take(isolation: self) {
      self.identity = identity
      if self.status.isRunning {
        try await self.listenAgain()
        await self.updateTrackers()
      }
    }
  }

  /// Lists it on its trackers, or stops, as its configuration says, with what's current.
  func updateTrackers() async {
    let trackers = self.configuration.trackers
    guard self.status.isRunning, self.configuration.listsOnTrackers, !trackers.isEmpty else {
      if self.isListedOnTrackers {
        await self.registrar.stop()
        self.isListedOnTrackers = false
      }
      return
    }
    let listing = HotlineTrackerRegistrar.Listing(
      port: self.publicPorts.plain ?? self.status.port ?? self.configuration.port,
      users: UInt16(clamping: self.activeSessions().count),
      encryptedPort: self.publicPorts.secure ?? self.status.encryptedPort ?? 0,
      name: self.configuration.name,
      description: self.configuration.description
    )
    if self.isListedOnTrackers {
      await self.registrar.update(trackers: trackers)
      await self.registrar.update(listing: listing)
    } else {
      await self.registrar.start(trackers: trackers, listing: listing)
      self.isListedOnTrackers = true
    }
  }

  /// The ports people on the internet reach it on, where they're not the ones it listens on.
  public struct PublicPorts: Sendable, Equatable {
    public var plain: UInt16?
    public var secure: UInt16?

    public init(plain: UInt16? = nil, secure: UInt16? = nil) {
      self.plain = plain
      self.secure = secure
    }
  }

  /// Says which ports people on the internet reach it on, as its router opened them, for
  /// trackers to list it with, or that they're the ones it listens on, with none.
  public func advertise(publicPorts: PublicPorts) async {
    guard publicPorts != self.publicPorts else {
      return
    }
    self.publicPorts = publicPorts
    await self.updateTrackers()
  }

  private func listenAgain() async throws {
    await self.stopListening()
    try await self.listen()
  }

  /// Stops every listener, letting go of them first, so their ending isn't taken for a failure.
  private func stopListening() async {
    let listeners = self.listeners
    self.listeners = []
    self.listenerTasks.forEach { $0.cancel() }
    self.listenerTasks = []
    for listener in listeners {
      await listener.stop()
    }
  }

  /// A listener that ended by itself, while the server's running, as when the network went away
  /// under it, or the Mac couldn't open another connection. The server listens again, once in a
  /// while, and stops, saying why, if it can't.
  private func listenerEnded(_ listener: NetSocket.Listener) async {
    await self.lifecycle.take(isolation: self) {
      await self.recover(from: listener)
    }
  }

  private func recover(from listener: NetSocket.Listener) async {
    guard self.status.isRunning, self.listeners.contains(where: { $0 === listener }) else {
      return
    }
    let now = ContinuousClock.now
    let retried = self.relistenedAt.map { now - $0 < .seconds(30) } ?? false
    self.relistenedAt = now
    do {
      guard !retried else {
        throw StartFailure.cannotListen(listener.port, "it stopped taking connections")
      }
      self.log("Port \(listener.port) stopped taking connections, so it's listening again")
      try await self.listenAgain()
    } catch {
      let reason = "Your server stopped, as it couldn't go on listening on port \(listener.port)."
      self.log(reason)
      self.eventSink.yield(.failed(reason))
      await self.stopNow(message: "The server stopped.")
    }
  }

  private func listen() async throws {
    // Never two sets at once.
    if !self.listeners.isEmpty {
      await self.stopListening()
    }
    // Each port's transfers are on the one after, so neither can be the last there is.
    let ports = [self.configuration.port, self.configuration.encryption.port]
    if let port = ports.first(where: { $0 == 0 || $0 == .max }) {
      throw StartFailure.cannotListen(port, "it can't be \(port)")
    }
    let interface: NWInterface.InterfaceType? = self.configuration.reach == .thisMac ? .loopback : nil
    var socketConfig = NetSocket.Config()
    socketConfig.enableKeepAlive = true
    socketConfig.keepAliveIdleTime = 60
    socketConfig.receiveHighWaterMark = min(max(64 * 1024, self.configuration.limits.maxTransactionSize), 16 * 1024 * 1024)
    socketConfig.maxBufferBytes = 2 * socketConfig.receiveHighWaterMark + 64 * 1024
    // Its connections' work, TLS and all, gives way to the app's own.
    socketConfig.priority = .utility
    // Each reply goes out as it's sent, rather than being held back to go with whatever's next.
    socketConfig.noDelay = true

    // Banned people aren't turned away here, before they've said anything, but when they log in,
    // so their Hotline can tell them why.
    let encrypted = self.configuration.encryption.isEnabled ? self.identity : nil
    let refusesPlain = encrypted != nil && self.configuration.encryption.isRequired
    let tls: TLSPolicy?
    do {
      tls = try encrypted.map { encrypted in
        try .server(identity: encrypted.identity) { options in
          sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        }
      }
    } catch {
      // A keychain identity always has both, so this shouldn't happen. If it does, saying so beats
      // running without the encryption that was asked for.
      throw StartFailure.cannotListen(self.configuration.encryption.port, "your server's certificate or key couldn't be used")
    }
    let timeout = self.configuration.limits.handshakeTimeout

    /// Listens on one port, saying which when it can't.
    func open(_ port: UInt16, tls: TLSPolicy? = nil, service: NWListener.Service? = nil, transfers: Bool = false) async throws -> NetSocket.Listener {
      do {
        return try await NetSocket.listen(port: port, tls: tls ?? .disabled, config: socketConfig, interface: interface, service: service, readyTimeout: timeout) { [gate, addressing, activity] endpoint in
          let address = addressing(endpoint)
          guard let refusal = transfers ? gate.transferRefusal(for: address) : gate.refusal(for: address) else {
            return true
          }
          activity.turnedAway(address, because: refusal)
          return false
        }
      } catch NetSocketError.failed(let underlying as NWError) where underlying == .posix(.EADDRINUSE) {
        throw StartFailure.portInUse(port)
      } catch {
        throw StartFailure.cannotListen(port, error.localizedDescription)
      }
    }

    // Each port with what comes in on it: people, then file transfers on the port after, which an
    // encrypted-only server only takes encrypted.
    var listening: [(NetSocket.Listener, Role)] = []
    do {
      let plain = try await open(self.configuration.port, service: self.bonjourService(encryptedPort: encrypted == nil ? nil : self.configuration.encryption.port))
      listening.append((plain, .people(refusesPlain ? .refusing : .plain)))
      if !refusesPlain {
        listening.append((try await open(self.configuration.port + 1, transfers: true), .transfers(encrypted: false)))
      }
      if let tls {
        listening.append((try await open(self.configuration.encryption.port, tls: tls), .people(.encrypted)))
        listening.append((try await open(self.configuration.encryption.port + 1, tls: tls, transfers: true), .transfers(encrypted: true)))
      }
    } catch {
      for (listener, _) in listening {
        await listener.stop()
      }
      self.log("Couldn't listen: \(error.localizedDescription)")
      throw error
    }

    self.listeners = listening.map(\.0)
    self.listenerTasks = listening.map { listener, role in
      HotlineServerWork.task { [weak self] in
        for await socket in listener {
          switch role {
          case .people(let door):
            await self?.accept(socket, door: door)
          case .transfers(let encrypted):
            await self?.acceptTransfer(socket, encrypted: encrypted)
          }
        }
        if !Task.isCancelled {
          await self?.listenerEnded(listener)
        }
      }
    }

    var status = HotlineServerStatus()
    status.isRunning = true
    status.port = listening.first?.0.port
    status.encryptedPort = listening.first { if case .people(.encrypted) = $0.1 { true } else { false } }?.0.port
    status.refusesUnencrypted = refusesPlain
    self.status = status
    self.eventSink.yield(.started(status))
  }

  /// The Bonjour advertisement, if it's wanted, saying the encrypted port when there is one. A
  /// server only for this Mac is only advertised to this Mac.
  private func bonjourService(encryptedPort: UInt16?) -> NWListener.Service? {
    guard self.configuration.advertisesOnNetwork else {
      return nil
    }
    let record = encryptedPort.map { NWTXTRecord(["tlsport": String($0)]) } ?? NWTXTRecord()
    return NWListener.Service(name: HotlineServerText.serviceName(self.configuration.name), type: "_hotline._tcp", domain: nil, txtRecord: record)
  }

  // MARK: - Connections

  /// Takes a connection that's just arrived, and serves it until it ends.
  private func accept(_ socket: NetSocket, door: HotlineServerConnection.Door) {
    let id = self.nextConnectionID
    self.nextConnectionID += 1
    let connection = HotlineServerConnection(id: id, socket: socket, address: self.addressing(socket.remoteEndpoint), door: door, maxQueuedBytes: self.configuration.limits.maxQueuedBytes, counter: self.statistics)
    self.gate.opened(connection.address)
    var session = Session(connection: connection)
    session.requestAllowance = HotlineServerAllowance(burst: self.configuration.limits.requestBurst)
    session.hidesWords = self.configuration.hidesOffensiveWords
    self.sessions[id] = session
    HotlineServerWork.task {
      await self.serve(connection)
    }
  }

  private func serve(_ connection: HotlineServerConnection) async {
    do {
      try await Self.within(self.configuration.limits.handshakeTimeout) {
        try await connection.readHandshake()
      }
    } catch {
      // What sends something else, or nothing at all, isn't a Hotline app, as when the port's
      // scanned for what's on it. One that only connects and closes isn't counted.
      if !(error is NetSocketError) {
        self.activity.turnedAway(connection.address, because: .notHotline)
      }
      await self.end(connection.id)
      return
    }
    do {
      if let refusal = await self.refusal(for: connection) {
        connection.answerHandshake(accepted: false)
        self.activity.turnedAway(connection.address, because: refusal)
        await self.end(connection.id, notify: false, closeAtOnce: false)
        return
      }
      connection.answerHandshake(accepted: true)
      self.sessions[connection.id]?.stage = .loggingIn
      self.expire(connection.id, ifStillAt: .loggingIn, after: self.configuration.limits.loginTimeout)

      while let stage = self.sessions[connection.id]?.stage {
        // Until they've come in, all anyone sends is a login, or that they agree, which are small.
        let limit = stage == .active ? self.configuration.limits.maxTransactionSize : Self.maxTransactionBeforeJoining
        let transaction = try await connection.readTransaction(limit: limit)
        // Nothing more is read from them until this one's handled, so waiting here, when they've
        // sent more than they can, slows them down, and only them.
        guard let wait = self.waitForRequest(from: connection.id) else {
          break
        }
        if wait > .zero {
          try await Task.sleep(for: wait)
        }
        await self.handle(transaction, from: connection.id)
      }
    } catch {
      if self.sessions[connection.id]?.stage != .active, !(error is NetSocketError) {
        self.log("Dropped \(connection.address): \(error)")
      }
    }
    await self.end(connection.id)
  }

  /// How long to wait before handling someone's next request, for them to keep to `requestBurst`
  /// and `requestsPerSecond`, or nil if they never could.
  private func waitForRequest(from id: Int) -> Duration? {
    let limits = self.configuration.limits
    guard let wait = self.sessions[id]?.requestAllowance.reserve(burst: limits.requestBurst, perSecond: limits.requestsPerSecond) else {
      return nil
    }
    if wait > .zero, let session = self.sessions[id] {
      self.noteSlowedDown(session)
    }
    return wait
  }

  /// Counts something someone sent that was held back, or refused, as they sent more than the
  /// server takes.
  // MARK: - Offensive Words

  /// What someone wrote, as everyone's sent it: with swearing and slurs hidden while the server
  /// hides them, as text alone, since a classic client's own bytes would still have them.
  func hidingWords(_ said: HotlineServerText.Said) -> HotlineServerText.Said {
    guard self.configuration.hidesOffensiveWords else {
      return said
    }
    let hidden = HotlineOffensiveWords.hidden(said.text)
    return hidden == said.text ? said : HotlineServerText.Said(hidden)
  }

  /// Text as everyone's sent it, as above.
  func hidingWords(_ text: String) -> String {
    self.configuration.hidesOffensiveWords ? HotlineOffensiveWords.hidden(text) : text
  }

  /// An article as everyone's sent it, with offensive words hidden in its title, who posted it, and
  /// what it says, while the server hides them.
  func hidingWords(_ article: HotlineServerNewsArticle) -> HotlineServerNewsArticle {
    guard self.configuration.hidesOffensiveWords else {
      return article
    }
    return HotlineServerNewsArticle(
      number: article.number, parent: article.parent, title: self.hidingWords(article.title), poster: self.hidingWords(article.poster),
      login: article.login, address: article.address, posted: article.posted, flags: article.flags,
      body: article.body.map { self.hidingWords($0) }, size: article.size
    )
  }

  /// Hides offensive words in the names of everyone on, or shows them again, as the switch for it
  /// is turned, telling everyone of those it changes.
  func hidingWordsChanged() {
    let hides = self.configuration.hidesOffensiveWords
    for (id, session) in self.sessions {
      let shown = session.shownName
      self.sessions[id]?.hidesWords = hides
      if self.sessions[id]?.shownName != shown {
        self.announceChange(of: id)
      }
    }
  }

  func noteSlowedDown(_ session: Session) {
    self.activity.count(.slowedDown, visitor: session.visitor, lull: HotlineServerActivityLog.lull) { entry in
      entry.name = session.name.isEmpty ? nil : session.name
      entry.address = session.connection.address
    }
  }

  /// How many times what someone says to others can be refused within `floodWindow` before
  /// they're taken to be flooding, when where they're from is kept out for `temporaryBan`.
  static let floodRefusals = 10
  static let floodWindow: Duration = .seconds(60)
  /// How long a temporary ban keeps someone out, whether an admin or the host chose it, or the
  /// server did, for flooding, as classic servers had it.
  public static let temporaryBan: Duration = .seconds(30 * 60)

  /// Counts something someone said to others that was refused, as they'd said more than they're
  /// allowed. Refused `floodRefusals` times within `floodWindow`, they're flooding, and they're
  /// disconnected, unless they can't be.
  func noteRefused(_ session: Session) {
    self.noteSlowedDown(session)
    let id = session.connection.id
    guard !session.isHost, !session.access.contains(.cantBeDisconnected), var refusals = self.sessions[id]?.refusals else {
      return
    }
    let now = ContinuousClock.now
    refusals.removeAll { now - $0 >= Self.floodWindow }
    refusals.append(now)
    guard refusals.count >= Self.floodRefusals else {
      self.sessions[id]?.refusals = refusals
      return
    }
    // Counted afresh, so they're only removed once.
    self.sessions[id]?.refusals = []
    HotlineServerWork.task {
      await self.removeForFlooding(id)
    }
  }

  /// The most someone can send in one transaction before they've come in.
  static let maxTransactionBeforeJoining = 8 * 1024

  /// Why a connection that just said hello can't come in, or nil if it can. When too many are
  /// still on their way in, whoever's been at it longest makes way.
  private func refusal(for connection: HotlineServerConnection) async -> HotlineServerActivity.Reason? {
    if connection.door == .refusing {
      return .insecure
    }
    let limits = self.configuration.limits
    let headroom = connection.isLoopback ? HotlineServerGate.headroomForThisMac : 0
    if self.sessions.count > limits.maxConnections.addingSaturated(headroom) {
      return .full
    }
    // Counted again, now it's ready, as connections whose TLS was still being set up weren't yet
    // when they were let in.
    if !connection.isLoopback {
      for (key, share) in HotlineServerGate.counted(connection.address) {
        let open = self.sessions.values.count { other in
          HotlineServerGate.counted(other.connection.address).contains { $0.key == key }
        }
        if open > limits.maxConnectionsPerAddress.multipliedSaturated(by: share) {
          return .tooMany
        }
      }
    }
    let waiting = self.sessions.values.filter { $0.stage != .active && $0.connection.id != connection.id }
    // Those still on their way in, by every group they count in: their address, or IPv6 /64,
    // and their IPv6 /48, which gets several times as many.
    var waitingIn: [String: [Session]] = [:]
    for session in waiting where !session.connection.isLoopback {
      for (key, _) in HotlineServerGate.counted(session.connection.address) {
        waitingIn[key, default: []].append(session)
      }
    }
    if !connection.isLoopback, HotlineServerGate.counted(connection.address).contains(where: { key, share in
      waitingIn[key, default: []].count >= limits.maxWaitingPerAddress.multipliedSaturated(by: share)
    }) {
      return .tooMany
    }
    if waiting.count >= limits.maxWaiting {
      // The one that's waited longest of those in the group with the most waiting, someone
      // elsewhere before anyone on this Mac, which is the host.
      func crowd(_ session: Session) -> Int {
        HotlineServerGate.counted(session.connection.address).map { waitingIn[$0.key, default: []].count }.max() ?? 0
      }
      let elsewhere = waiting.filter { !$0.connection.isLoopback }
      let oldest = elsewhere.max { a, b in
        crowd(a) != crowd(b) ? crowd(a) < crowd(b) : a.connection.id > b.connection.id
      } ?? waiting.min { $0.connection.id < $1.connection.id }
      if let oldest {
        self.activity.turnedAway(oldest.connection.address, because: .tooSlow)
        await self.end(oldest.connection.id)
      }
    }
    return nil
  }

  /// Closes a connection if it's still at `stage` after `duration`.
  func expire(_ id: Int, ifStillAt stage: Session.Stage, after duration: Duration) {
    HotlineServerWork.task { [weak self] in
      try? await Task.sleep(for: duration)
      await self?.endIfStill(id, at: stage)
    }
  }

  private func endIfStill(_ id: Int, at stage: Session.Stage) async {
    guard self.sessions[id]?.stage == stage else {
      return
    }
    await self.end(id)
  }

  /// Forgets a connection and closes it, telling everyone else they've left if they'd logged in.
  func end(_ id: Int, notify: Bool = true, closeAtOnce: Bool = true) async {
    guard let session = self.sessions.removeValue(forKey: id) else {
      return
    }
    self.gate.closed(session.connection.address)
    self.dropOffers(of: id)
    if closeAtOnce {
      await session.connection.close()
    } else {
      session.connection.finish()
    }
    guard session.stage == .active else {
      return
    }

    self.userConnections[session.userID] = nil
    if notify {
      for other in self.activeSessions() {
        var left = self.newTransaction(.notifyOfUserDelete)
        left.setFieldUInt16(type: .userID, val: session.userID)
        self.send(left, to: other)
      }
    }
    self.leaveChats(session.userID, notify: notify)
    self.eventSink.yield(.personLeft(id: session.userID))
    if let visit = session.visitID {
      self.activity.endVisit(visit)
    }
    await self.updateTrackers()
  }

  // MARK: - Sending

  /// A new transaction from the server, not a reply.
  func newTransaction(_ type: HotlineTransactionType) -> HotlineTransaction {
    defer { self.nextTransactionID &+= 1 }
    return HotlineTransaction(id: self.nextTransactionID, type: type)
  }

  /// Queues a transaction for someone, disconnecting them if they've stopped reading.
  func send(_ transaction: HotlineTransaction, to session: Session) {
    guard !session.connection.send(transaction) else {
      return
    }
    let id = session.connection.id
    HotlineServerWork.task {
      await self.dropStalled(id)
    }
  }

  private func dropStalled(_ id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    self.activity.note(self.entry(.disconnected, about: session, detail: HotlineServerActivity.Reason.notReading.rawValue))
    await self.end(id)
  }

  func reply(to request: HotlineTransaction, in id: Int, _ build: (inout HotlineTransaction, HotlineTextEncoding) -> Void = { _, _ in }) {
    guard let session = self.sessions[id] else {
      return
    }
    var reply = HotlineTransaction(id: request.id, type: .reply)
    reply.isReply = 1
    build(&reply, session.textEncoding)
    self.send(reply, to: session)
  }

  func replyError(to request: HotlineTransaction, in id: Int, _ message: String) {
    guard let session = self.sessions[id] else {
      return
    }
    var reply = HotlineTransaction(id: request.id, type: .reply)
    reply.isReply = 1
    reply.errorCode = 1
    reply.setFieldText(type: .errorText, val: message, encoding: session.textEncoding)
    self.send(reply, to: session)
  }

  /// Sends someone a message from the server, as classic servers do for something they
  /// couldn't do that they don't reply to. It's from the host, unless `fromServer`, for what the
  /// server says itself, which classic clients then show as a Server Message, not an Administrator
  /// Message.
  func tell(_ id: Int, _ message: String, fromServer: Bool = false) {
    guard let session = self.sessions[id] else {
      return
    }
    var notice = self.newTransaction(.serverMessage)
    notice.setFieldText(type: .data, val: HotlineServerText.lineBreaks(message, for: session.textEncoding), encoding: session.textEncoding)
    if fromServer {
      notice.setFieldUInt16(type: .chatOptions, val: 1)
    }
    self.send(notice, to: session)
  }

  /// Tells someone what someone else said, as a message from the server, as they said it.
  func tell(_ id: Int, _ said: HotlineServerText.Said) {
    guard let session = self.sessions[id] else {
      return
    }
    var notice = self.newTransaction(.serverMessage)
    notice.setFieldData(type: .data, val: Data(said.bytes(for: session.textEncoding)))
    self.send(notice, to: session)
  }

  /// What someone wrote in a field, read as they write, no further than `limit` bytes.
  func said(_ field: HotlineTransactionField?, limit: Int, from id: Int) -> HotlineServerText.Said? {
    let session = self.sessions[id]
    return HotlineServerText.said(field, limit: limit, in: session?.textEncoding ?? .utf8, isSure: session?.encodingShown == .sure)
  }

  /// The name someone gave in a field, read and tidied as they write, with the bytes they gave it
  /// in, or nil for none.
  func givenName(_ field: HotlineTransactionField?, from id: Int) -> (name: String, sent: [UInt8])? {
    guard let said = self.said(field, limit: 1_024, from: id) else {
      return nil
    }
    let name = HotlineServerText.name(said.text)
    guard !name.isEmpty else {
      return nil
    }
    let encoding = self.sessions[id]?.encodingShown == .sure ? said.originalEncoding : .macOSRoman
    return (name, HotlineServerText.classicName(Array(field?.data.prefix(1_024) ?? []), in: encoding))
  }

  /// Whether someone can say something to others now that costs `bytes`, as `textBurst` and
  /// `textPerSecond` allow, taking it if so. Anything counts as at least 128 bytes, and nothing as
  /// more than a whole burst, so whatever fits in a message can be sent.
  func takeText(_ bytes: Int = 0, from id: Int) -> Bool {
    self.takeText(cost: self.textCost(bytes), from: id)
  }

  /// Takes the rest of what something costs, now that it's known to come to `bytes`, from someone
  /// who paid for `paid` of it when they said it.
  func takeText(_ bytes: Int, paid: Int, from id: Int) -> Bool {
    let rest = self.textCost(bytes) - self.textCost(paid)
    return rest <= 0 || self.takeText(cost: rest, from: id)
  }

  /// What saying `bytes` to others costs, as `takeText` counts it.
  private func textCost(_ bytes: Int) -> Double {
    Double(min(max(bytes, 128), max(self.configuration.limits.textBurst, 1)))
  }

  private func takeText(cost: Double, from id: Int) -> Bool {
    let limits = self.configuration.limits
    return self.sessions[id]?.textAllowance.take(cost, burst: limits.textBurst, perSecond: Double(limits.textPerSecond)) ?? false
  }

  /// Tells someone something, as to slow down, but no more than every ten seconds, so the telling
  /// isn't a flood too.
  func tellSparingly(_ id: Int, _ message: String) {
    let now = ContinuousClock.now
    if let told = self.sessions[id]?.toldSparinglyAt, now - told < .seconds(10) {
      return
    }
    self.sessions[id]?.toldSparinglyAt = now
    self.tell(id, message, fromServer: true)
  }

  /// Why something someone said to others was turned away, as they'd said a lot `within` a while,
  /// and when they can try again, after what didn't happen, if that's said too: "Your message
  /// wasn't sent, because you've sent a lot in a short time. Try again in 20 seconds."
  static func refusal(_ what: String? = nil, done: String = "sent", within: String = "in a short time", wait: Duration?) -> String {
    let why = wait == nil ? "you've \(done) as much as this server allows" : "you've \(done) a lot \(within)"
    let again = wait.map { " Try again in \(Self.waitText($0))." } ?? ""
    guard let what else {
      return why.prefix(1).uppercased() + why.dropFirst() + "." + again
    }
    return "\(what), because \(why).\(again)"
  }

  /// A wait as it's said, rounded up: whole seconds under a minute, minutes under two hours, hours
  /// under two days, and days from then, as in "20 seconds", "30 minutes" or "7 days".
  static func waitText(_ wait: Duration) -> String {
    let exactly = Double(wait.components.seconds) + Double(wait.components.attoseconds) / 1e18
    let seconds = max(1, Int(exactly.rounded(.up)))
    guard seconds >= 60 else {
      return seconds == 1 ? "1 second" : "\(seconds) seconds"
    }
    let minutes = Int((Double(seconds) / 60).rounded(.up))
    guard minutes >= 120 else {
      return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
    let hours = Int((Double(seconds) / 3_600).rounded(.up))
    guard hours >= 48 else {
      return "\(hours) hours"
    }
    return "\(Int((Double(seconds) / 86_400).rounded(.up))) days"
  }

  /// How long until someone can say something that costs `bytes`, as `takeText` counts it, when
  /// they've paid for `paid` of it already, or nil when they never can, as the server gives no more.
  func textWait(_ bytes: Int, paid: Int? = nil, from id: Int) -> Duration? {
    let cost = self.textCost(bytes) - (paid.map { self.textCost($0) } ?? 0)
    return self.sessions[id]?.textAllowance.wait(for: max(cost, 0), perSecond: Double(self.configuration.limits.textPerSecond))
  }

  /// Tells everyone someone changed what they show, once what they can say allows it, which is at
  /// once unless they've been changing it over and over. Changes made while they wait go out
  /// together.
  func announceChangeSoon(of id: Int) {
    guard let session = self.sessions[id], session.stage == .active, !session.announcementPending else {
      return
    }
    if self.takeText(from: id) {
      self.announceChange(of: id)
      return
    }
    let perSecond = Double(self.configuration.limits.textPerSecond)
    guard let wait = self.sessions[id]?.textAllowance.wait(for: 128, perSecond: perSecond) else {
      // It never fills again, so it waits for nothing.
      self.announceChange(of: id)
      return
    }
    self.sessions[id]?.announcementPending = true
    HotlineServerWork.task { [weak self] in
      try? await Task.sleep(for: wait)
      await self?.announcePending(id)
    }
  }

  private func announcePending(_ id: Int) {
    guard self.sessions[id]?.announcementPending == true else {
      return
    }
    self.sessions[id]?.announcementPending = false
    self.announceChangeSoon(of: id)
  }

  func activeSessions() -> [Session] {
    self.sessions.values.filter { $0.stage == .active }.sorted { $0.userID < $1.userID }
  }

  func session(forUser userID: UInt16) -> Session? {
    self.userConnections[userID].flatMap { self.sessions[$0] }
  }

  // MARK: - Housekeeping

  /// The most activity kept, however long it's kept for: lines of chat, and everything else, so
  /// however much is said, nothing else is pushed out.
  public static let activityKept: (chat: Int, other: Int) = (100_000, 100_000)

  /// How long housekeeping waits, once something's waiting to be written, for what comes with it,
  /// so a busy moment is written at once, and how often how busy it's been is written, as what's
  /// read of it counts what hasn't been.
  static let gathering: Duration = .seconds(1)
  static let statisticsInterval: Duration = .seconds(60)

  /// Writes what's happened, and how busy it's been, to the database, and says so, when anything
  /// has happened.
  func writeActivity() async {
    await self.writeActivity(andStatistics: true)
  }

  private func writeActivity(andStatistics: Bool) async {
    do {
      if try await self.database.writeActivity(keeping: self.configuration.activityDays > 0) {
        self.eventSink.yield(.activityRecorded)
      }
      if andStatistics {
        try await self.database.writeStatistics()
      }
    } catch {
      self.log("Couldn't write activity: \(error)")
    }
    let lost = self.activity.takeLost()
    if lost > 0 {
      self.log("Let go of \(lost) entries of activity, as too many were waiting to be written")
    }
  }

  /// Does the housekeeping that's due, and says how long until more is: what's waiting to be
  /// written, how busy it's been once a minute, transfers that have stopped going, and who's gone
  /// idle and what's expired. Transfers are timed out by the second, so it's a second while any
  /// are going, five while anyone's on, and half a minute while no one is, as a server no one's
  /// using shouldn't keep waking the Mac.
  func keepHouseDue(now: ContinuousClock.Instant = .now) async -> Duration {
    if self.activity.hasWaiting {
      await self.writeActivity(andStatistics: false)
    }
    if now - self.statisticsWrittenAt >= Self.statisticsInterval {
      self.statisticsWrittenAt = now
      do {
        try await self.database.writeStatistics()
      } catch {
        self.log("Couldn't write how busy it's been: \(error)")
      }
    }
    if !self.running.isEmpty {
      self.endStuckTransfers(now: now)
    }
    let every: Duration = self.sessions.isEmpty && self.offers.isEmpty ? .seconds(30) : .seconds(5)
    if self.houseKeptAt.map({ now - $0 >= every }) ?? true {
      self.houseKeptAt = now
      await self.keepHouse()
    }
    return self.running.isEmpty ? every : .seconds(1)
  }

  /// Rests for `wait`, with room for the Mac to wake for it along with something else, unless
  /// something's waiting to be written, or until something is. Says whether that's why it's done.
  private func rest(for wait: Duration) async -> Bool {
    guard !self.activity.hasWaiting else {
      return true
    }
    let nap = HotlineServerWork.task {
      _ = try? await Task.sleep(for: wait, tolerance: wait / 4)
    }
    self.nap = nap
    await withTaskCancellationHandler {
      await nap.value
    } onCancel: {
      nap.cancel()
    }
    self.nap = nil
    return self.activity.hasWaiting
  }

  /// Something's waiting to be written: housekeeping stops resting, to write it in a moment.
  func wakeHousekeeping() {
    self.nap?.cancel()
  }

  /// Every few seconds: who's gone idle, and which failed logins and one-time logins have expired.
  /// Every few minutes, activity that's too old, or more than's kept, is forgotten.
  func keepHouse() async {
    let now = ContinuousClock.now
    let idleAfter = self.configuration.limits.idleAfter
    for session in self.activeSessions() where !session.isIdle && now - session.lastActivity >= idleAfter {
      self.sessions[session.connection.id]?.isIdle = true
      self.announceChange(of: session.connection.id)
    }
    self.failedLogins = self.failedLogins.compactMapValues { times in
      let recent = times.filter { now - $0 < .seconds(60) }
      return recent.isEmpty ? nil : recent
    }
    self.oneTimeLogins = self.oneTimeLogins.filter { $0.value > now }
    self.dropExpiredOffers(now: now)
    self.gate.prune()
    if self.activityPrunedAt.map({ now - $0 >= .seconds(300) }) ?? true {
      self.activityPrunedAt = now
      await self.pruneActivity()
    }
  }

  /// Forgets activity older than it's kept for, and more than's kept, and statistics older than
  /// they're kept for.
  public func pruneActivity() async {
    let kept = Self.activityKept
    let days = Double(self.configuration.activityDays)
    do {
      try await self.database.pruneActivity(before: .now.addingTimeInterval(-days * 86_400), keepingChat: kept.chat, keepingOther: kept.other)
      try await self.database.pruneStatistics(before: .now.addingTimeInterval(-HotlineServerDatabase.statisticsKept))
    } catch {
      self.log("Couldn't forget old activity: \(error)")
    }
  }

  /// What's going on now: who's on, what's being transferred, and how fast it's sending and
  /// taking in.
  public func liveStatistics() -> HotlineServerLiveStatistics {
    let rates = self.statistics.rates()
    return HotlineServerLiveStatistics(people: self.activeSessions().count, transfers: self.running.count, sending: rates.sending, receiving: rates.receiving)
  }

  static func gateLimits(_ configuration: HotlineServerConfiguration) -> HotlineServerGate.Limits {
    let limits = configuration.limits
    return HotlineServerGate.Limits(
      newPerMinutePerAddress: limits.newConnectionsPerMinutePerAddress,
      newPerSecond: limits.newConnectionsPerSecond,
      openPerAddress: limits.maxConnectionsPerAddress,
      openInAll: limits.maxConnections,
      // The listener gives each this long to be ready, and a little more.
      arrivingFor: limits.handshakeTimeout + .seconds(5),
      onlyThisNetwork: !configuration.internet.isOn
    )
  }

  /// Whether `address` is this Mac or on a network it's on, who can connect while the internet
  /// isn't let in: private, link-local and VPN addresses, like Tailscale's, and those on this
  /// Mac's own networks.
  public static func isOnThisNetwork(_ address: String) -> Bool {
    HotlineServerGate.isOnThisNetwork(address)
  }

  /// What people from outside are told as the server becomes only for its network.
  static let outsidersMessage = "This server is now only for people on its network."

  /// Disconnects everyone who came from outside the networks this Mac is on, and ends transfers
  /// from there, as the server becomes only for them.
  private func disconnectOutsiders() async {
    for session in Array(self.sessions.values) where !HotlineServerGate.isOnThisNetwork(session.connection.address) {
      var notice = self.newTransaction(.disconnectMessage)
      notice.setFieldText(type: .data, val: Self.outsidersMessage, encoding: session.textEncoding)
      session.connection.send(notice)
      if session.stage == .active {
        self.activity.note(self.entry(.disconnected, about: session, detail: HotlineServerActivity.Reason.outsideNetwork.rawValue))
      }
      await self.end(session.connection.id, closeAtOnce: false)
    }
    for (id, socket) in self.transferSockets where !HotlineServerGate.isOnThisNetwork(self.addressing(socket.remoteEndpoint)) {
      self.endTransfer(id)
    }
    await self.writeActivity()
  }

  /// Tells everyone, them included, that someone's name, icon or status changed.
  func announceChange(of id: Int) {
    guard let session = self.sessions[id], session.stage == .active else {
      return
    }
    for other in self.activeSessions() {
      self.send(self.userChange(session, for: other), to: other)
    }
    self.eventSink.yield(.personChanged(self.person(session)))
  }

  /// A 301 saying who someone is now, as `recipient` reads text.
  func userChange(_ session: Session, for recipient: Session) -> HotlineTransaction {
    var change = self.newTransaction(.notifyOfUserChange)
    change.setFieldUInt16(type: .userID, val: session.userID)
    change.setFieldUInt16(type: .userIconID, val: session.iconID)
    change.setFieldUInt16(type: .userFlags, val: session.flags)
    change.setFieldData(type: .userName, val: Data(session.spokenName.bytes(for: recipient.textEncoding)))
    return change
  }

  func person(_ session: Session) -> HotlineServerPerson {
    HotlineServerPerson(
      id: session.userID,
      visitor: session.visitor,
      name: session.name,
      iconID: session.iconID,
      login: session.login,
      address: session.connection.address,
      isEncrypted: session.connection.isEncrypted,
      clientVersion: session.clientVersion,
      connectedAt: session.connectedAt,
      isIdle: session.isIdle,
      isAdmin: session.access.contains(.canDisconnectUsers)
    )
  }

  func allocateUserID() -> UInt16 {
    repeat {
      self.nextUserID = self.nextUserID == UInt16.max ? 1 : self.nextUserID + 1
    } while self.userConnections[self.nextUserID] != nil
    return self.nextUserID
  }

  // MARK: - For the App

  /// Everyone logged in, in the order they joined.
  public func people() -> [HotlineServerPerson] {
    self.activeSessions().map(self.person)
  }

  /// Disconnects someone, telling them why.
  public func disconnect(personID: UInt16, message: String = "You were disconnected.") async {
    guard let session = self.session(forUser: personID) else {
      return
    }
    var notice = self.newTransaction(.disconnectMessage)
    notice.setFieldText(type: .data, val: message, encoding: session.textEncoding)
    session.connection.send(notice)
    var entry = self.entry(.disconnected, about: session)
    entry.actor = HotlineServerVisitor.host
    self.activity.note(entry)
    await self.end(session.connection.id, closeAtOnce: false)
    await self.writeActivity()
  }

  /// Sends someone a message from the server.
  public func message(personID: UInt16, _ text: String) {
    guard let session = self.session(forUser: personID) else {
      return
    }
    self.tell(session.connection.id, text)
  }

  /// Sends everyone a message from the server, from its host.
  public func broadcast(_ text: String) async {
    for session in self.activeSessions() {
      self.tell(session.connection.id, text)
    }
    self.activity.note(HotlineServerActivity(kind: .broadcast, visitor: HotlineServerVisitor.host, detail: HotlineServerText.kept(text), actor: HotlineServerVisitor.host))
    await self.writeActivity()
  }

  /// A login for this Mac's own Hotline to connect as an admin with, without anyone having to know
  /// a password. It works once, only from this Mac, within a minute.
  public func issueLocalAdminLogin() -> (login: String, password: String) {
    var random = SystemRandomNumberGenerator()
    let password = Data((0..<18).map { _ in UInt8.random(in: .min ... .max, using: &random) }).base64EncodedString()
    self.oneTimeLogins[password] = .now + .seconds(60)
    return (Self.adminLogin, password)
  }

  /// The account made for whoever runs the server.
  public static let adminLogin = "admin"
  /// The account guests get, whose access can be changed like any other's.
  public static let guestLogin = "guest"

  // MARK: - Logging

  /// Notes something in the system's log, for working out what went wrong. What people typed,
  /// and their addresses, are kept private there.
  func log(_ message: String) {
    self.logger.info("\(message, privacy: .private)")
  }

  /// An entry of activity about someone, as they are now.
  func entry(_ kind: HotlineServerActivity.Kind, about session: Session, detail: String? = nil) -> HotlineServerActivity {
    HotlineServerActivity(
      kind: kind, visitor: session.visitor, name: session.name.isEmpty ? nil : session.name,
      login: session.login, address: session.connection.address, detail: detail
    )
  }

  /// Writes `data` to `socket`, closing it if that takes longer than `duration`, as a client that
  /// stops reading would otherwise hold the write, and the socket, for good. A write can't be
  /// stopped any other way.
  static func write(_ data: Data, to socket: NetSocket, within duration: Duration) async throws {
    let deadline = HotlineServerWork.task {
      try? await Task.sleep(for: duration)
      if !Task.isCancelled {
        await socket.forceClose()
      }
    }
    defer { deadline.cancel() }
    try await socket.write(data)
  }

  /// Runs `operation`, giving up after `duration`. The operation has to stop when it's cancelled,
  /// as reads do and writes don't, for which there's `write(_:to:within:)`.
  static func within<T: Sendable>(_ duration: Duration, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask {
        try await operation()
      }
      group.addTask {
        try await Task.sleep(for: duration)
        throw CancellationError()
      }
      defer { group.cancelAll() }
      return try await group.next()!
    }
  }
}

// MARK: - Sessions

extension HotlineServer {
  /// Everything about one connection: who it is once logged in, and how far along it is.
  struct Session: Sendable {
    enum Stage: Sendable, Equatable {
      /// Waiting for the client to say hello.
      case greeting
      /// Waiting for it to log in.
      case loggingIn
      /// Logged in; a classic client reading the agreement before it's let in.
      case agreeing
      /// In, and shown to everyone.
      case active
    }

    let connection: HotlineServerConnection
    var stage: Stage = .greeting
    var userID: UInt16 = 0
    var name: String = "" {
      didSet {
        self.hideName()
      }
    }
    /// Whether offensive words in their name are hidden from everyone, as the server has it.
    var hidesWords = false {
      didSet {
        self.hideName()
      }
    }
    /// Their name as everyone's shown it while offensive words are hidden, when that hides any.
    private(set) var hiddenName: String?
    var iconID: UInt16 = 0
    var options: HotlineUserOptions = []
    var automaticResponse: HotlineServerText.Said?
    /// Their name as they sent it, tidied, to pass on to other classic clients as they wrote it,
    /// and to read again once how they write is sure. Nil for a name the server gave them.
    var sentName: [UInt8]?
    /// The account they logged in with, or nil for a guest without one.
    var login: String?
    /// Whether they're this Mac's own Hotline, in with a login the server handed it, who can do
    /// everything whatever happens to the accounts.
    var isHost = false
    var access: HotlineUserAccessOptions = []
    var clientVersion: Int = 0
    var textEncoding: HotlineTextEncoding = .utf8
    /// What their text has shown of how they write, which, once it's sure, doesn't change.
    var encodingShown = EncodingShown.nothing
    var connectedAt = Date.now
    var lastActivity = ContinuousClock.now
    var isIdle = false
    /// Their visit, in the server's activity, once they're in.
    var visitID: Int64?
    /// What they can still say to others, in bytes, for keeping chat and messages to a sensible
    /// pace, and to how often everyone's told they've changed.
    var textAllowance = HotlineServerAllowance(burst: 0)
    var toldSparinglyAt: ContinuousClock.Instant?
    /// A change to how they show, waiting for them to be able to say it.
    var announcementPending = false
    /// The same for requests of every kind, which a flood runs out of.
    var requestAllowance = HotlineServerAllowance(burst: 0)
    /// When what they said to others was refused lately, to tell when they're flooding.
    var refusals: [ContinuousClock.Instant] = []

    init(connection: HotlineServerConnection) {
      self.connection = connection
    }

    /// The status bits clients show: idle, admin, refuses messages, refuses chats.
    var flags: UInt16 {
      var flags: UInt16 = 0
      if self.isIdle { flags |= 0x0001 }
      if self.access.contains(.canDisconnectUsers) { flags |= 0x0002 }
      if self.options.contains(.refusePrivateMessages) { flags |= 0x0004 }
      if self.options.contains(.refusePrivateChat) { flags |= 0x0008 }
      return flags
    }

    var user: HotlineUser {
      HotlineUser(id: self.userID, iconID: self.iconID, status: self.flags, name: self.shownName)
    }

    /// Their name as others are shown it.
    var shownName: String {
      self.hiddenName ?? self.name
    }

    /// Their name, to pass on: to other classic clients as they wrote it, if they're one, unless
    /// what they wrote is hidden.
    var spokenName: HotlineServerText.Said {
      if let hiddenName = self.hiddenName {
        return HotlineServerText.Said(hiddenName)
      }
      return HotlineServerText.Said(text: self.name, original: self.textEncoding.isClassic ? self.sentName : nil, in: self.textEncoding)
    }

    private mutating func hideName() {
      let hidden = self.hidesWords ? HotlineOffensiveWords.hidden(self.name) : self.name
      self.hiddenName = hidden == self.name ? nil : hidden
    }

    /// Who they are as servers list people, for someone who reads `encoding`.
    func record(for encoding: HotlineTextEncoding) -> Data {
      var data: [UInt8] = []
      data.append(self.userID, endian: .big)
      data.append(self.iconID, endian: .big)
      data.append(self.flags, endian: .big)
      let name = self.spokenName.bytes(for: encoding, limit: HotlineTransactionField.maximumDataSize - 8)
      data.append(UInt16(name.count), endian: .big)
      data.append(contentsOf: name)
      return Data(data)
    }

    /// Who they are, as what they can do at once is counted: their account, or, for a guest,
    /// where they're from, as anyone can come in as a guest as many times over as they like.
    var person: String {
      if self.isHost {
        return "host"
      }
      if let login = self.login, HotlineServerAccount.key(for: login) != Self.guestKey {
        return "account " + HotlineServerAccount.key(for: login)
      }
      return "address " + HotlineServerGate.group(of: self.connection.address)
    }

    /// How they're named in the log.
    var displayName: String {
      self.name.isEmpty ? self.connection.address : self.name
    }

    /// Who they are in the server's activity: the host, their account, or, for a guest, or anyone
    /// who hasn't logged in, where they're from.
    var visitor: HotlineServerVisitor.ID {
      if self.isHost {
        return HotlineServerVisitor.host
      }
      if let login = self.login, HotlineServerAccount.key(for: login) != Self.guestKey {
        return HotlineServerVisitor.account(login)
      }
      return HotlineServerVisitor.address(self.connection.address)
    }

    private static let guestKey = HotlineServerAccount.key(for: HotlineServer.guestLogin)
  }

  /// A private chat: who's in it, who's been asked, and what it's about.
  struct PrivateChat: Sendable {
    var members: [UInt16] = []
    var invited: Set<UInt16> = []
    var subject = HotlineServerText.Said("")
  }

  /// What someone's text has shown of how they write: nothing yet, so it's guessed from their
  /// client's version; that they're a classic client, though not which encoding they write; or
  /// how they write, for sure.
  enum EncodingShown: Sendable {
    case nothing
    case classic
    case sure
  }
}

/// The key and certificate a server answers encrypted connections with, and the certificate on
/// its own, to show.
public struct HotlineServerTLSIdentity: @unchecked Sendable {
  public let identity: SecIdentity
  public let certificate: Data

  public init(identity: SecIdentity, certificate: Data) {
    self.identity = identity
    self.certificate = certificate
  }
}

/// Banned addresses: those saved, those banned until the server stops, and those kept out for a
/// while, as for flooding. An IPv6 address is banned by its /64 network, as
/// `HotlineServerGate.group(of:)` has it, which one machine usually has the whole of.
final class HotlineServerBanList: Sendable {
  private struct Bans {
    var addresses: Set<String> = []
    /// Those kept out for a while, with when each can come back.
    var until: [String: ContinuousClock.Instant] = [:]
    /// Networks, as a ban written with "/" or a star covers, for good, and for a while.
    var ranges: Set<HotlineServerAddressRange> = []
    var rangesUntil: [HotlineServerAddressRange: ContinuousClock.Instant] = [:]
  }

  private let bans = OSAllocatedUnfairLock(initialState: Bans())

  /// Whether `address` is banned, itself, by its network, or by a range it's in.
  func contains(_ address: String, now: ContinuousClock.Instant = .now) -> Bool {
    let group = HotlineServerGate.group(of: address)
    return self.bans.withLock { bans in
      bans.addresses.contains(address) || bans.addresses.contains(group) || bans.ranges.contains { $0.contains(address) }
        || Self.end(of: [address, group], covering: address, in: &bans, now: now) != nil
    }
  }

  /// When `address` can come back, when it's only kept out for a while, or nil when it isn't, or
  /// it's banned for longer.
  func ends(_ address: String, now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant? {
    let group = HotlineServerGate.group(of: address)
    return self.bans.withLock { bans in
      if bans.addresses.contains(address) || bans.addresses.contains(group) || bans.ranges.contains(where: { $0.contains(address) }) {
        return nil
      }
      return Self.end(of: [address, group], covering: address, in: &bans, now: now)
    }
  }

  /// Takes every ban there is, as written, for good, or until a time, in place of those it had.
  func replace(forGood: [String], until timed: [String: ContinuousClock.Instant]) {
    var fresh = Bans()
    for banned in forGood {
      if let range = Self.range(banned) {
        fresh.ranges.insert(range)
      } else {
        fresh.addresses.insert(banned)
      }
    }
    for (banned, until) in timed {
      if let range = Self.range(banned) {
        fresh.rangesUntil[range] = max(fresh.rangesUntil[range] ?? until, until)
      } else {
        fresh.until[banned] = max(fresh.until[banned] ?? until, until)
      }
    }
    let built = fresh
    self.bans.withLock { $0 = built }
  }

  func insert(_ address: String) {
    self.bans.withLock { bans in
      if let range = Self.range(address) {
        bans.ranges.insert(range)
      } else {
        bans.addresses.insert(address)
      }
    }
  }

  /// Keeps `address` out until `until`, or for longer, if it's kept out already, forgetting those
  /// whose time is up.
  func insert(_ address: String, until: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) {
    self.bans.withLock { bans in
      bans.until = bans.until.filter { $0.value > now }
      bans.rangesUntil = bans.rangesUntil.filter { $0.value > now }
      if let range = Self.range(address) {
        bans.rangesUntil[range] = max(bans.rangesUntil[range] ?? until, until)
      } else {
        bans.until[address] = max(bans.until[address] ?? until, until)
      }
    }
  }

  func remove(_ address: String) {
    self.bans.withLock { bans in
      bans.addresses.remove(address)
      bans.until[address] = nil
      if let range = Self.range(address) {
        bans.ranges.remove(range)
        bans.rangesUntil[range] = nil
      }
    }
  }

  /// A ban written as a network, with "/" or a star, which is matched by what's in it, or nil for
  /// one address, which is matched as it is.
  private static func range(_ banned: String) -> HotlineServerAddressRange? {
    guard banned.contains("/") || banned.contains("*") else {
      return nil
    }
    return HotlineServerAddressRange(banned)
  }

  /// The latest that any of `keys`, or a range `address` is in, is kept out until, forgetting those
  /// whose time is up.
  private static func end(of keys: [String], covering address: String, in bans: inout Bans, now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
    var latest = Self.end(of: keys, in: &bans, now: now)
    for (range, until) in bans.rangesUntil where range.contains(address) {
      if until <= now {
        bans.rangesUntil[range] = nil
      } else {
        latest = max(latest ?? until, until)
      }
    }
    return latest
  }

  /// The latest that any of `keys` is kept out until, forgetting those whose time is up.
  private static func end(of keys: [String], in bans: inout Bans, now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
    var latest: ContinuousClock.Instant?
    for key in keys {
      guard let until = bans.until[key] else {
        continue
      }
      if until <= now {
        bans.until[key] = nil
      } else {
        latest = max(latest ?? until, until)
      }
    }
    return latest
  }
}
#endif
