#if os(macOS)
import AppKit
import Foundation
import Network
import NetSocket
import Observation
import os
import SystemConfiguration

/// The server this Mac hosts, as Settings, its Activity window and the menu bar show it: whether
/// it's running, who's on, what's happened, and how it's set up. Everything about it lives in one
/// folder, in Application Support, which moves with the Mac; the server itself is made the first
/// time it's needed. How it fits in on this Mac, in the menu bar and with sleep, is kept apart from
/// that, in this Mac's preferences, as it doesn't move with the server. It comes back on whenever
/// Hotline opens, if it was on when Hotline quit; opening Hotline at login is Hotline's own setting.
@MainActor @Observable
final class ServerHost {
  static let shared = ServerHost(
    folder: HotlineServerFolder(url: URL.applicationSupportDirectory.appending(component: "Hotline Server", directoryHint: .isDirectory)),
    keychainLabel: "Hotline Server",
    affectsThisMac: true
  )

  enum State: Equatable {
    case stopped
    case starting
    case running
    case stopping
  }

  let folder: HotlineServerFolder
  private let keychainLabel: String
  /// Whether it changes anything about this Mac beyond its folder: this Mac's preferences, its
  /// login items, sleep, and the ports the router opens to it, which a test's host never does.
  private let affectsThisMac: Bool
  /// It, reached from the internet: the router's ports, its address, and its name.
  let internet: HostInternet

  private(set) var configuration: HotlineServerConfiguration
  private(set) var state: State = .stopped
  /// What went wrong last, to show, with what puts it right, or nil.
  var problem: HostProblem?
  /// The page of Settings ▸ Server something asked to show, as a problem's fix does, or nil once
  /// it has.
  var settingsPageRequest: HostSettingsPage?
  private(set) var status = HotlineServerStatus()
  private(set) var people: [HotlineServerPerson] = []
  private(set) var trackerResults: [UUID: HotlineServerTrackerResult] = [:]
  /// How each tracker answered when it was last asked for its list, and when they all last were.
  private(set) var trackerChecks: [UUID: HostTrackerCheck] = [:]
  @ObservationIgnored var trackersCheckedAt: ContinuousClock.Instant?
  /// The certificate secure connections are answered with, to show.
  private(set) var certificate: Data?
  /// Why it isn't taking secure connections, when it should be but can't, or nil.
  private(set) var secureProblem: String?
  /// Goes up whenever accounts change, so whatever lists them looks again.
  private(set) var accountsVersion = 0
  /// Goes up whenever anyone's banned or let back in, so whatever lists bans looks again.
  private(set) var bansVersion = 0
  /// How many accounts there are, once they've been counted.
  private(set) var accountCount: Int?
  /// How many posts the board has, and topics and articles the news has, once they've been
  /// counted, which `countNews()` does.
  var newsCounts: NewsCounts?
  /// Goes up whenever activity's written, so whatever shows it looks again.
  private(set) var activityVersion = 0
  /// Who the Activity window should show, when something asked it to show someone.
  var activityRequest: ActivityRequest?
  /// When Settings was last asked to show the server, by something that opened it, as the menu
  /// bar does, or nil once it has.
  var settingsRequest: Date?
  /// When it started, while it's running.
  private(set) var startedAt: Date?
  /// The folder files are shared from, where it is now, while it can be found.
  var sharedFolder: URL?
  /// The shared folder's name, as it was last seen, for one that can't be found now.
  var sharedFolderName: String?
  /// Why the folder chosen can't be shared from where it is now, as when it's been moved to the
  /// Trash.
  var sharedFolderRefusal: String?
  /// Downloads and uploads going now, as of when they were last looked at.
  var transfers: [HotlineServerTransfer] = []
  /// The shared folder, as it's open for Hotline to use, to close when another's chosen.
  @ObservationIgnored var sharedFolderAccess: URL?
  /// How many openings of the shared folder are asked for and not done.
  var sharedFolderOpenings = 0
  /// Whether the shared folder's being opened, which isn't a problem yet, however it turns out.
  var isOpeningSharedFolder: Bool {
    self.sharedFolderOpenings > 0
  }
  /// Opening the shared folder, the last asked for, which the next waits for, so they're done in
  /// turn.
  @ObservationIgnored var sharedFolderOpening: Task<Void, Never>?

  /// Whether it's in the menu bar.
  private(set) var showsMenuBarItem: Bool
  /// Whether this Mac's kept from going to sleep on its own while it runs.
  private(set) var keepsMacAwake: Bool
  /// Whether it's ever been on, on this Mac. Until it has, Settings welcomes the host to it.
  private(set) var hasStarted: Bool
  /// The name the host last posted to the board under, from Settings, or empty for the server's
  /// own, which then follows the server's as it's renamed.
  private(set) var boardPostName: String

  @ObservationIgnored private(set) var server: HotlineServer?
  @ObservationIgnored private var preparing: Task<HotlineServer, any Error>?
  /// Changes of configuration the server's taking, one after another.
  @ObservationIgnored private var applying: Task<Void, Never>?
  @ObservationIgnored private var isImporting = false
  @ObservationIgnored private var listening: Task<Void, Never>?
  /// What keeps App Nap, and sleep if that's wanted, from slowing it while it runs.
  @ObservationIgnored private var processActivity: (any NSObjectProtocol)?

  init(folder: HotlineServerFolder, keychainLabel: String, affectsThisMac: Bool) {
    self.folder = folder
    self.keychainLabel = keychainLabel
    self.affectsThisMac = affectsThisMac
    self.internet = HostInternet(reachesOut: affectsThisMac)
    let isNew = !FileManager.default.fileExists(atPath: folder.configurationURL.path(percentEncoded: false))
    var configuration = (try? folder.loadConfiguration()) ?? HotlineServerConfiguration()
    if isNew, affectsThisMac {
      configuration.name = Self.personalName
    }
    Self.keepOptionalsSensible(&configuration, from: configuration)
    self.configuration = configuration
    let defaults = UserDefaults.standard
    self.showsMenuBarItem = affectsThisMac && defaults.bool(forKey: Self.menuBarKey)
    self.keepsMacAwake = affectsThisMac && defaults.bool(forKey: Self.awakeKey)
    self.hasStarted = affectsThisMac && defaults.bool(forKey: Self.startedKey)
    self.boardPostName = affectsThisMac ? defaults.string(forKey: Self.boardPostNameKey) ?? "" : ""
    // The internet side takes the settings now, so a domain in use is where people connect from
    // the start, as Domain name says, rather than once the server's first on. Nothing's asked of
    // the router or the internet while it's off.
    self.updateInternet()
    self.startOpeningSharedFolder()
  }

  /// A new server's name, after whoever uses this Mac, as "Dustin's Server", to change before it's
  /// first on.
  static var personalName: String {
    let first = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
    return first.isEmpty ? HotlineServerConfiguration().name : "\(first)'s Server"
  }

  var isRunning: Bool {
    self.state == .running
  }

  /// Whether how it listens can change: its ports, its encryption, and where it takes
  /// connections from. Only while it's stopped, so a running server is always all one way, never
  /// encrypted-only, say, with people still on who came in without encryption, or listening on a
  /// port it no longer says it's on.
  var canChangeListening: Bool {
    self.state == .stopped
  }

  // MARK: - Starting and Stopping

  /// Starts it as Hotline opens, at login or any other time, if it was running when Hotline last
  /// quit, as quitting leaves it marked. Called as Hotline finishes launching.
  func startAtLaunch() {
    guard self.affectsThisMac, UserDefaults.standard.bool(forKey: Self.runningKey) else {
      return
    }
    Task {
      await self.start()
    }
  }

  /// Where this Mac keeps whether it was running, so it starts again with Hotline, whether it's
  /// ever been on, and how it fits in on this Mac.
  private static let runningKey = "server running"
  private static let startedKey = "server has started"
  private static let menuBarKey = "server in menu bar"
  private static let awakeKey = "server keeps mac awake"
  private static let boardPostNameKey = "server board post name"

  func start() async {
    guard self.state == .stopped, !self.isImporting else {
      return
    }
    self.state = .starting
    self.problem = nil
    Self.makeRoomForConnections()
    let started = self.configuration
    do {
      let server = try await self.prepare()
      // Looked for again, as one that couldn't be found may be back.
      await self.openSharedFolder()
      await self.handSharedFolder(to: server)
      try await server.update(started)
      try await server.update(identity: started.encryption.isEnabled ? try await self.loadSecureIdentity() : nil)
      await server.setBanners(await self.bannerImages(), changeEvery: started.bannerInterval)
      try await server.start()
      self.status = await server.status
      self.people = await server.people()
      self.state = .running
      self.startedAt = .now
      self.holdActivity(true)
      self.remember(running: true)
      if !self.hasStarted {
        self.hasStarted = true
        if self.affectsThisMac {
          UserDefaults.standard.set(true, forKey: Self.startedKey)
        }
      }
      self.updateInternet()
      // Whatever was changed while it started, it takes now.
      if self.configuration != started {
        self.applyToServer(from: started, to: self.configuration)
      }
    } catch {
      self.state = .stopped
      self.problem = Self.problem(error)
    }
  }

  /// Stops it at once: everyone's disconnected, told `message`, or the usual words for nil, and
  /// every transfer ends.
  func stop(message: String? = nil) async {
    guard self.state == .running, let server = self.server else {
      return
    }
    self.state = .stopping
    await server.stop(message: message ?? HotlineServer.defaultStopMessage)
    self.people = []
    self.transfers = []
    self.status = HotlineServerStatus()
    self.state = .stopped
    self.startedAt = nil
    self.holdActivity(false)
    self.remember(running: false)
    self.updateInternet()
  }

  /// Has the router open the server's ports while it's running with the internet on, and close
  /// them otherwise, and its name follow it.
  func updateInternet() {
    self.internet.update(server: self.server, isRunning: self.isRunning, listening: self.status, settings: self.configuration.internet, folder: self.folder)
  }

  /// Makes the server, and opens its database, with the accounts every server starts with, the
  /// first time. Whoever asks while it's being made gets the same one.
  func prepare() async throws -> HotlineServer {
    if let server = self.server {
      return server
    }
    if let preparing = self.preparing {
      return try await preparing.value
    }
    let folder = self.folder
    let configuration = self.configuration
    let reachesOut = self.affectsThisMac
    let preparing = Task { () async throws -> HotlineServer in
      let database = try await HotlineServerWork.run { try folder.openDatabase() }
      let server = HotlineServer(configuration: configuration, database: database)
      // A test's server fetches no feed from the internet, unless the test says how.
      if !reachesOut {
        await server.setFeedFetch { _ in
          throw HotlineServerFeedFailure.unreachable("A test's server doesn't reach the internet.")
        }
      }
      try await server.prepare()
      // What's older than it's kept for goes, whether or not it's ever started.
      await server.pruneActivity()
      return server
    }
    self.preparing = preparing
    defer { self.preparing = nil }
    let server = try await preparing.value
    if let existing = self.server {
      return existing
    }
    self.server = server
    self.listening = Self.relay(server.events, to: self)
    return server
  }

  /// How often what the server's doing is shown, at most: what happens in between is shown
  /// together, so a busy server, or one under attack, doesn't keep the app busy too.
  nonisolated static let updateInterval: Duration = .milliseconds(250)

  /// Passes a server's events on to `host`, away from the main thread, a batch at a time.
  private nonisolated static func relay(_ events: AsyncStream<HotlineServerEvent>, to host: ServerHost) -> Task<Void, Never> {
    let batch = EventBatch()
    return HotlineServerWork.task { [weak host] in
      for await event in events {
        guard batch.add(event) else {
          continue
        }
        // The first of a batch: the rest that arrive soon after go with it.
        HotlineServerWork.task { [weak host] in
          try? await Task.sleep(for: Self.updateInterval)
          await host?.handle(batch.take())
        }
      }
    }
  }

  /// Events waiting to be shown.
  private final class EventBatch: Sendable {
    private let events = OSAllocatedUnfairLock<[HotlineServerEvent]>(initialState: [])

    /// Adds an event, saying whether it's the first since the batch was last taken.
    func add(_ event: HotlineServerEvent) -> Bool {
      self.events.withLock { events in
        events.append(event)
        return events.count == 1
      }
    }

    func take() -> [HotlineServerEvent] {
      self.events.withLock { events in
        defer { events.removeAll() }
        return events
      }
    }
  }

  private func handle(_ events: [HotlineServerEvent]) {
    var people = self.people
    var recorded = false
    for event in events {
      switch event {
      case .started(let status):
        self.status = status
      case .stopped:
        people = []
      case .failed(let reason):
        // It stopped by itself.
        if self.state == .running {
          self.state = .stopped
          self.status = HotlineServerStatus()
          self.startedAt = nil
          self.problem = HostProblem(reason)
          self.holdActivity(false)
          self.updateInternet()
        }
      case .personJoined(let person):
        people.removeAll { $0.id == person.id }
        people.append(person)
      case .personChanged(let person):
        if let index = people.firstIndex(where: { $0.id == person.id }) {
          people[index] = person
        }
      case .personLeft(let id):
        people.removeAll { $0.id == id }
      case .accountsChanged:
        self.accountsVersion += 1
        self.accountCount = nil
      case .bansChanged:
        self.bansVersion += 1
      case .activityRecorded:
        recorded = true
      case .trackerUpdated(let id, let result):
        self.trackerResults[id] = result
      }
    }
    if people != self.people {
      self.people = people
    }
    if recorded {
      self.activityVersion += 1
    }
  }

  /// Lets Hotline keep open as many files as a busy server needs, one for each connection, as apps
  /// start out able to keep only 256, which the app's own needs share.
  private static func makeRoomForConnections() {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
      return
    }
    let wanted: rlim_t = 4_096
    guard limit.rlim_cur < wanted else {
      return
    }
    limit.rlim_cur = min(wanted, limit.rlim_max)
    setrlimit(RLIMIT_NOFILE, &limit)
  }

  /// Keeps App Nap from slowing it down while it runs, and keeps this Mac from going to sleep on
  /// its own too, if that's wanted. Its display can still sleep.
  private func holdActivity(_ hold: Bool) {
    if let activity = self.processActivity {
      ProcessInfo.processInfo.endActivity(activity)
      self.processActivity = nil
    }
    guard hold else {
      return
    }
    let options: ProcessInfo.ActivityOptions = self.keepsMacAwake && self.affectsThisMac ? [.userInitiated, .idleSystemSleepDisabled] : .userInitiatedAllowingIdleSystemSleep
    self.processActivity = ProcessInfo.processInfo.beginActivity(options: options, reason: "Hosting a Hotline server")
  }

  private func remember(running: Bool) {
    if self.affectsThisMac {
      UserDefaults.standard.set(running, forKey: Self.runningKey)
    }
  }

  // MARK: - On This Mac

  /// Puts it in the menu bar, or takes it out.
  func showMenuBarItem(_ shows: Bool) {
    self.showsMenuBarItem = shows
    if self.affectsThisMac {
      UserDefaults.standard.set(shows, forKey: Self.menuBarKey)
    }
  }

  /// Keeps the name the host posted to the board under for their next post: empty when it's the
  /// server's own, so it goes on being the server's as that's renamed.
  func rememberBoardPostName(_ name: String) {
    let name = name.trimmingCharacters(in: .whitespaces)
    let kept = name == self.configuration.name ? "" : name
    self.boardPostName = kept
    if self.affectsThisMac {
      UserDefaults.standard.set(kept, forKey: Self.boardPostNameKey)
    }
  }

  /// Keeps this Mac from going to sleep on its own while it runs, or lets it.
  func keepMacAwake(_ keeps: Bool) {
    self.keepsMacAwake = keeps
    if self.affectsThisMac {
      UserDefaults.standard.set(keeps, forKey: Self.awakeKey)
    }
    if self.isRunning {
      self.holdActivity(true)
    }
  }

  /// Asks Settings to show the server, as it opens.
  func requestSettings() {
    self.settingsRequest = .now
  }

  // MARK: - Showing It

  /// How it is, in a few words: "Offline", "Starting…", or "Online · 2 people connected".
  var statusText: String {
    switch self.state {
    case .stopped:
      "Offline"
    case .starting:
      "Starting…"
    case .stopping:
      "Stopping…"
    case .running:
      switch self.people.count {
      case 0:
        "Online"
      case 1:
        "Online · 1 person connected"
      case let count:
        "Online · \(count) people connected"
      }
    }
  }

  /// This Mac's name on the network, which Bonjour answers to.
  private var hostName: String? {
    (SCDynamicStoreCopyLocalHostName(nil) as String?).map { "\($0).local" }
  }

  /// Where people on this network reach it: this Mac's name there, or its address, when it has no
  /// name.
  var networkAddress: String? {
    self.hostName ?? HostInternet.localAddress
  }

  /// Whether people connect to it securely, as the lock on its globe says: while it's on, whether
  /// it's taking secure connections, and before then, as it always will unless its certificate
  /// can't be had.
  var takesSecureConnections: Bool {
    !self.isRunning || self.status.encryptedPort != nil
  }

  /// Where people on the internet reach it: while the router lets them through, its domain, once
  /// that points here, or its address. Before then, the domain that's used, unless it's known not
  /// to work, or else the address it will have, as far as it's known.
  var internetAddress: String? {
    self.internet.host ?? self.internet.domainInUse ?? self.internet.expectedAddress
  }

  /// The link people connect with, while it's running: from anywhere, by its name or address,
  /// while the router lets them through, or on this network. It's a secure one, while it takes
  /// secure connections, which Hotline then always connects with securely, whatever port it's on.
  var link: String? {
    if let host = self.internet.host {
      return self.link(to: host, secure: true) { self.internet.outsidePort($0) }
    }
    return self.localLink
  }

  /// The link people on this network connect with, by this Mac's name on it.
  var localLink: String? {
    self.hostName.flatMap { self.link(to: $0, secure: true) { $0 } }
  }

  /// Whether `link` reaches people anywhere, not just on this network.
  var linksFromAnywhere: Bool {
    self.internet.host != nil
  }

  /// A plain link, which every Hotline app opens, to wherever `link` is, while older apps can
  /// connect too.
  var linkForOlderApps: String? {
    guard self.status.encryptedPort != nil, !self.status.refusesUnencrypted else {
      return nil
    }
    if let host = self.internet.host {
      return self.link(to: host, secure: false) { self.internet.outsidePort($0) }
    }
    return self.hostName.flatMap { self.link(to: $0, secure: false) { $0 } }
  }

  /// A link to `host`, with the ports it listens on as `outside` has them reached.
  private func link(to host: String, secure: Bool, outside: (UInt16) -> UInt16) -> String? {
    guard let port = self.status.port else {
      return nil
    }
    let tlsPort = secure ? self.status.encryptedPort.map { Int(outside($0)) } : nil
    return Server.link(address: host, port: Int(outside(port)), tlsPort: tlsPort)
  }

  /// Puts a link, or anything else, on the pasteboard, to paste elsewhere.
  static func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  /// How busy it's been from `date` on, to the hour.
  func statistics(since date: Date) async throws -> HotlineServerStatistics {
    let server = try await self.prepare()
    return try await server.database.statistics(since: date)
  }

  /// How busy each hour's been from `date` on, by when the hour started. Hours nothing was counted
  /// in are left out.
  func hourlyStatistics(since date: Date) async throws -> [Date: HotlineServerStatistics] {
    let server = try await self.prepare()
    let hours = try await server.database.hourlyStatistics(since: date)
    return Dictionary(uniqueKeysWithValues: hours.map { hour, counts in
      (Date(timeIntervalSince1970: Double(hour) * 3_600), counts)
    })
  }

  /// What's going on now, while it's running: who's on, what's being transferred, and how fast.
  func liveStatistics() async -> HotlineServerLiveStatistics? {
    guard self.isRunning, let server = self.server else {
      return nil
    }
    return await server.liveStatistics()
  }

  /// What went wrong, as someone setting up a server would put it.
  static func describe(_ error: any Error) -> String {
    switch error {
    case HotlineServer.StartFailure.portInUse(let port):
      return "Port \(port) is being used by another app. Quit it, or choose other ports for your server."
    case HotlineServer.StartFailure.cannotListen(let port, let reason):
      return "Hotline couldn't listen on port \(port): \(reason)"
    case HotlineServerIdentity.Failure.keychain(let status):
      return "Your server's key couldn't be put in the keychain (\(status))."
    case HotlineServerDatabase.Failure.newerVersion:
      return "Your server's data was saved by a newer version of Hotline. Update Hotline to use it."
    default:
      return error.localizedDescription
    }
  }

  /// What went wrong, as it's said, with what puts it right, when something in Hotline does:
  /// other ports, for one that's taken, or a newer Hotline, for data a newer one saved.
  static func problem(_ error: any Error) -> HostProblem {
    let fix: HostProblem.Fix? = switch error {
    case HotlineServer.StartFailure.portInUse(_), HotlineServer.StartFailure.cannotListen(_, _):
      .ports
    case HotlineServerDatabase.Failure.newerVersion:
      .update
    default:
      nil
    }
    return HostProblem(Self.describe(error), fix: fix)
  }

  // MARK: - Settings

  /// Changes its configuration, saves it, and has the running server take it, signing its
  /// certificate again when its name changes.
  func update(_ change: (inout HotlineServerConfiguration) -> Void) {
    var configuration = self.configuration
    change(&configuration)
    if !self.canChangeListening {
      // Kept as it is until it's stopped, whatever asked.
      configuration.port = self.configuration.port
      configuration.encryption = self.configuration.encryption
      configuration.reach = self.configuration.reach
    }
    configuration.activityDays = HotlineServerConfiguration.activityDaysAllowed.clamp(configuration.activityDays)
    Self.keepOptionalsSensible(&configuration, from: self.configuration)
    guard configuration != self.configuration else {
      return
    }
    let old = self.configuration
    self.configuration = configuration
    do {
      try self.folder.save(configuration)
    } catch {
      self.problem = HostProblem("Your server's settings couldn't be saved: \(error.localizedDescription)")
    }
    self.applyToServer(from: old, to: configuration)
    if old.internet != configuration.internet {
      self.updateInternet()
    }
  }

  /// Sets the domain names people connect with: a DuckDNS one, with the token DuckDNS gave for it,
  /// which Hotline keeps pointed at this Mac, and a domain of the host's own, which they point here
  /// themselves; either, both, or neither. DuckDNS has to take a new name or token first, which
  /// points the name here, and it throws, saying why, when it won't. Whether they're used is up
  /// to `usesName`.
  func setDomains(duckDNS: (name: HotlineServerConfiguration.Name, token: String)?, own: HotlineServerConfiguration.Domain?) async throws {
    if let duckDNS {
      if duckDNS.name != self.configuration.internet.name || duckDNS.token != self.folder.loadNameToken() {
        try await self.internet.check(duckDNS.name, token: duckDNS.token)
      }
      try self.folder.saveNameToken(duckDNS.token)
    } else {
      try self.folder.saveNameToken(nil)
    }
    self.update {
      $0.internet.name = duckDNS?.name
      $0.internet.ownDomain = own
    }
  }

  /// Sets the domain names, as `setDomains` does, and uses them, or, with neither, stops: as the
  /// Domain Name sheet does when it's done, as what's set up there is what's used.
  func useDomains(duckDNS: (name: HotlineServerConfiguration.Name, token: String)?, own: HotlineServerConfiguration.Domain?) async throws {
    try await self.setDomains(duckDNS: duckDNS, own: own)
    let uses = self.canUseDomain
    self.update { $0.internet.usesName = uses }
  }

  /// Stops using the domain names, keeping them, and the DuckDNS token, to use again.
  func stopUsingDomains() {
    self.update { $0.internet.usesName = false }
  }

  /// The token kept for the server's name, to show it's there.
  var hasNameToken: Bool {
    self.folder.loadNameToken() != nil
  }

  /// Whether there's a domain name to use: one of the host's own, or a DuckDNS one, with its token.
  var canUseDomain: Bool {
    let internet = self.configuration.internet
    return internet.ownDomain != nil || (internet.name != nil && self.hasNameToken)
  }

  /// Keeps what's optional on only while there's something to show: the first agreement written,
  /// or the first banner added, turns it on, and with none, it's off. Trackers are only ever
  /// listed on when Everyone's chosen, as it makes the server public, which stays chosen with
  /// none, for them to be added after. A domain name's only used while there is one.
  private static func keepOptionalsSensible(_ configuration: inout HotlineServerConfiguration, from old: HotlineServerConfiguration) {
    let hasAgreement = !configuration.agreement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let hadAgreement = !old.agreement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    configuration.showsAgreement = hasAgreement && (configuration.showsAgreement || !hadAgreement)
    configuration.showsBanner = !configuration.banners.isEmpty && (configuration.showsBanner || old.banners.isEmpty)
    configuration.internet.usesName = configuration.internet.usesName && configuration.internet.hasDomain
  }

  /// Has the server take a change of configuration, once it's taken any before it, whether or not
  /// it's running, so what it keeps, like how long activity's kept, is always as it's set. What
  /// only a running server uses, its certificate and banners, it takes when it's running, or as
  /// it starts.
  private func applyToServer(from old: HotlineServerConfiguration, to configuration: HotlineServerConfiguration) {
    guard let server = self.server else {
      return
    }
    let running = self.state == .running
    let previous = self.applying
    self.applying = Task {
      await previous?.value
      do {
        try await server.update(configuration)
        if running {
          if configuration.encryption.isEnabled, old.name != configuration.name || !old.encryption.isEnabled {
            // Signed again with the new name, with the same key, so it's still trusted.
            try await server.update(identity: try await self.loadSecureIdentity())
          } else if !configuration.encryption.isEnabled, old.encryption.isEnabled {
            try await server.update(identity: nil)
            self.certificate = nil
          }
          if old.banners != configuration.banners || old.bannerInterval != configuration.bannerInterval {
            await server.setBanners(await self.bannerImages(), changeEvery: configuration.bannerInterval)
          }
          self.status = await server.status
        }
        if old.activityDays != configuration.activityDays {
          await server.pruneActivity()
          self.activityChanged()
        }
      } catch {
        self.problem = Self.problem(error)
      }
    }
  }

  /// The key and certificate secure connections are answered with, made the first time, and
  /// signed with the server's name.
  private func loadIdentity() async throws -> HotlineServerTLSIdentity {
    let folder = self.folder.identityURL
    let name = self.configuration.name
    let label = self.keychainLabel
    let identity = try await HotlineServerWork.run {
      try HotlineServerIdentity.load(from: folder, name: name, label: label)
    }
    self.certificate = identity.certificate
    return identity
  }

  /// The certificate secure connections are answered with, to show, whether the server's on or
  /// off: the one it's using, or else the one it will, made from its key, which is made first if
  /// it's never been on.
  func certificateToShow() async throws -> Data {
    if let certificate = self.certificate {
      return certificate
    }
    let folder = self.folder.identityURL
    let name = self.configuration.name
    let certificate = try await HotlineServerWork.run {
      try HotlineServerIdentity.certificate(in: folder, name: name)
    }
    self.certificate = certificate
    return certificate
  }

  /// The identity for secure connections, or nil, saying why, when it can't be had, so the
  /// server runs without them rather than not at all. Only when older apps aren't let in, as then
  /// no one could connect, does that stop it.
  private func loadSecureIdentity() async throws -> HotlineServerTLSIdentity? {
    do {
      let identity = try await self.loadIdentity()
      self.secureProblem = nil
      return identity
    } catch {
      guard !self.configuration.encryption.isRequired else {
        throw error
      }
      self.secureProblem = "Secure connections aren't available: \(Self.describe(error))"
      self.certificate = nil
      return nil
    }
  }

  // MARK: - People

  func disconnect(_ person: HotlineServerPerson) async {
    await self.server?.disconnect(personID: person.id)
  }

  /// Bans someone on, for `length`, or for good without one, for `reason`, which they're told.
  func ban(_ person: HotlineServerPerson, for length: Duration?, reason: String? = nil) async {
    await self.server?.ban(personID: person.id, for: length, reason: reason)
  }

  func message(_ person: HotlineServerPerson, _ text: String) async {
    await self.server?.message(personID: person.id, text)
  }

  func broadcast(_ text: String) async {
    await self.server?.broadcast(text)
  }

  /// A server to connect to this one as its admin, with a login that works once, from here.
  func adminServer() async -> Server? {
    guard let server = self.server, self.state == .running, let port = self.status.port else {
      return nil
    }
    let (login, password) = await server.issueLocalAdminLogin()
    var target = Server(
      name: self.configuration.name, description: nil, address: "127.0.0.1", port: Int(port),
      tlsPort: self.status.encryptedPort.map(Int.init), login: login, password: password
    )
    target.tlsRequired = self.status.refusesUnencrypted
    return target
  }

  /// A server to connect to this one as a guest, to see it as visitors do, in a window of its own
  /// beside the admin's, which is on 127.0.0.1.
  func guestServer() -> Server? {
    guard self.state == .running, let port = self.status.port else {
      return nil
    }
    var target = Server(
      name: self.configuration.name, description: nil, address: "localhost", port: Int(port),
      tlsPort: self.status.encryptedPort.map(Int.init), login: nil, password: nil
    )
    target.tlsRequired = self.status.refusesUnencrypted
    return target
  }

  /// Whether a server found on the network is this one: on this Mac, on the port it's on.
  func isThisServer(address: String?, port: UInt16?) -> Bool {
    guard self.isRunning, let address, let port, port == self.status.port else {
      return false
    }
    let found = address.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    return found == self.hostName?.lowercased() || ["127.0.0.1", "::1", "localhost"].contains(found)
  }

  /// Whether a link's address and port reach this server, while it's running, as people share
  /// links to it from wherever they connected: on this Mac, by its name or an address on the
  /// network, on the port it listens on, plain or secure as the link is, or from the internet, by
  /// its domain or address there, on that port or the one the router opened for it.
  func isThisServer(linkAddress address: String, port: Int, secure: Bool) -> Bool {
    guard self.isRunning, let listening = secure ? self.status.encryptedPort : self.status.port else {
      return false
    }
    let found = address.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    let onThisMac = ["127.0.0.1", "::1", "localhost", self.hostName?.lowercased()].compactMap { $0 } + HostInternet.localAddresses
    if onThisMac.contains(found) {
      return port == Int(listening)
    }
    let fromInternet = [self.internet.host, self.internet.domainInUse, self.internet.address].compactMap { $0?.lowercased() }
    return fromInternet.contains(found) && (port == Int(self.internet.outsidePort(listening)) || port == Int(listening))
  }

  // MARK: - Moving

  /// Writes the whole server, but its shared files, to one file locked with `password`.
  func export(to url: URL, password: String) async throws {
    let server = try await self.prepare()
    try await HotlineServerArchive.export(self.folder, database: server.database, to: url, password: password)
  }

  /// Replaces this server with one exported elsewhere. It's stopped first, and what was here is
  /// kept aside, next to it, in case it's wanted.
  func importServer(from url: URL, password: String) async throws {
    // Not while it's on its way up or down, which would leave it running alongside.
    guard self.state == .stopped || self.state == .running, !self.isImporting else {
      throw HostFailure.busy
    }
    self.isImporting = true
    defer { self.isImporting = false }
    await self.stop()
    await self.applying?.value
    self.listening?.cancel()
    self.listening = nil
    self.server = nil
    try await HotlineServerArchive.import(from: url, password: password, into: self.folder)
    HotlineServerIdentity.removeFromKeychain(label: self.keychainLabel)
    self.configuration = (try? self.folder.loadConfiguration()) ?? HotlineServerConfiguration()
    // One brought from elsewhere has no folder chosen here, as its files didn't come with it.
    await self.openSharedFolder()
    self.accountsVersion += 1
    self.accountCount = nil
    self.activityVersion += 1
    self.updateInternet()
  }

  enum HostFailure: LocalizedError {
    /// It's starting or stopping, or importing already.
    case busy

    var errorDescription: String? {
      "Wait for your server to finish starting or stopping, then try again."
    }
  }

  /// Says activity's changed, so whatever shows it reads it again.
  func activityChanged() {
    self.activityVersion += 1
  }

  /// Counts the accounts, for showing how many there are.
  func countAccounts() async {
    guard let server = try? await self.prepare() else {
      return
    }
    // Guests' isn't anyone's account.
    self.accountCount = try? await server.database.accounts().count { !$0.isGuests }
  }

  /// What quitting would do to the people on, to warn of before quitting, or nil for nothing.
  var quitLoss: String? {
    switch self.people.count {
    case 0:
      nil
    case 1:
      "1 person is connected to your server, and will be disconnected with the message below."
    case let count:
      "\(count) people are connected to your server, and will be disconnected with the message below."
    }
  }

  /// How many people are on from outside the networks this Mac is on, who'd be disconnected if
  /// it became only for them.
  var peopleOutsideNetwork: Int {
    self.people.count { !HotlineServer.isOnThisNetwork($0.address) }
  }

  /// Tells everyone on `message`, and disconnects them, as Hotline quits, leaving the server to
  /// start again as Hotline opens, as it was on when it quit.
  func stopForQuitting(message: String) async {
    guard self.state == .running, let server = self.server else {
      return
    }
    await server.stop(message: message)
  }
}

/// Something that went wrong with the server, as Settings says it, and what puts it right, when
/// something in Hotline does.
struct HostProblem: Equatable {
  let text: String
  var fix: Fix?

  enum Fix: Equatable {
    /// Choosing other ports, on the Advanced page.
    case ports
    /// Updating Hotline.
    case update
    /// Choosing the folder files are shared from, on the Files page.
    case sharedFolder
  }

  init(_ text: String, fix: Fix? = nil) {
    self.text = text
    self.fix = fix
  }
}
// MARK: - Checking Trackers

/// How a tracker answered when it was last asked for its list of servers: online, with how many it
/// lists and, while yours is being listed, whether yours is one of them, or not, and why.
enum HostTrackerCheck: Equatable {
  case checking
  case online(servers: Int, listsYours: Bool?)
  case offline(String)
}

extension ServerHost {
  /// How a server's found in a tracker's list: by the address trackers see it at, when that's
  /// known, and otherwise by its name, either on a port it's listed with.
  struct TrackerIdentity: Sendable {
    let name: String
    let ports: Set<UInt16>
    let address: String?

    func isListed(as listing: HotlineTrackerListing) -> Bool {
      guard self.ports.contains(listing.port) else {
        return false
      }
      if let address = self.address {
        return listing.address == address
      }
      return (listing.name ?? "").trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(self.name) == .orderedSame
    }
  }

  /// How long a tracker has to answer with its list.
  static let trackerCheckTime: TimeInterval = 10

  /// Asks each tracker for its list, or those in `only`, all at once, saying whether each is
  /// online, how many servers it lists, and whether yours is one, while it's being listed. With
  /// `ifOlderThan`, as Audience opens, trackers asked that recently aren't asked again.
  func checkTrackers(only: [UUID]? = nil, ifOlderThan age: Duration? = nil) async {
    if let age, let last = self.trackersCheckedAt, ContinuousClock.now - last < age {
      return
    }
    let trackers = self.configuration.trackers.filter { only?.contains($0.id) ?? true }
    guard !trackers.isEmpty else {
      return
    }
    if only == nil {
      self.trackersCheckedAt = .now
    }
    let yours = self.trackerIdentity
    for tracker in trackers {
      self.trackerChecks[tracker.id] = .checking
    }
    await withTaskGroup(of: (UUID, HostTrackerCheck).self) { group in
      for tracker in trackers {
        group.addTask {
          (tracker.id, await Self.check(tracker, yours: yours))
        }
      }
      for await (id, check) in group where self.configuration.trackers.contains(where: { $0.id == id }) {
        self.trackerChecks[id] = check
      }
    }
  }

  /// Asks a tracker for its list, as `checkTrackers` does, whether or not your server's listed on
  /// it yet, as one's checked before it's added or changed.
  func checkTracker(_ tracker: HotlineServerConfiguration.Tracker) async -> HostTrackerCheck {
    await Self.check(tracker, yours: self.trackerIdentity)
  }

  /// Adds a tracker to list your server on, or changes the one with its id, with how it answered
  /// when it was checked, unless there are as many as there can be.
  func saveTracker(_ tracker: HotlineServerConfiguration.Tracker, check: HostTrackerCheck) {
    var saved = false
    self.update { configuration in
      if let index = configuration.trackers.firstIndex(where: { $0.id == tracker.id }) {
        configuration.trackers[index] = tracker
        saved = true
      } else if configuration.trackers.count < HotlineServerConfiguration.maxTrackers {
        configuration.trackers.append(tracker)
        saved = true
      }
    }
    if saved {
      self.trackerChecks[tracker.id] = check
      self.trackerResults[tracker.id] = nil
    }
  }

  /// Stops listing your server on a tracker.
  func removeTracker(_ id: UUID) {
    self.update { $0.trackers.removeAll { $0.id == id } }
    self.trackerChecks[id] = nil
    self.trackerResults[id] = nil
  }

  /// Lists your server on a tracker with a password, for one that only lists servers that know it,
  /// or with none, for an empty one.
  func setTrackerPassword(_ password: String, for id: UUID) {
    self.update { configuration in
      if let index = configuration.trackers.firstIndex(where: { $0.id == id }) {
        configuration.trackers[index].password = password
      }
    }
  }

  /// How it's listed on trackers, while it's being listed: running, for everyone to find.
  private var trackerIdentity: TrackerIdentity? {
    guard self.isRunning, self.configuration.listsOnTrackers else {
      return nil
    }
    let port = self.status.port ?? self.configuration.port
    // Only an address in numbers, as a tracker has it, not a name for it.
    let address = self.internet.address.flatMap { IPv4Address($0) == nil ? nil : $0 }
    return TrackerIdentity(
      name: self.configuration.name.trimmingCharacters(in: .whitespaces),
      ports: [port, self.configuration.port, self.internet.outsidePort(port)],
      address: address
    )
  }

  /// The port a tracker gives its list on, over TCP: the one before the port it takes listings on,
  /// as trackers have them, 5498 and 5499.
  nonisolated static func listPort(of tracker: HotlineServerConfiguration.Tracker) -> UInt16 {
    tracker.port > 1 ? tracker.port - 1 : tracker.port
  }

  /// Asks a tracker for its list, as Hotline's Servers window does.
  nonisolated static func check(_ tracker: HotlineServerConfiguration.Tracker, yours: TrackerIdentity?) async -> HostTrackerCheck {
    let host = tracker.host
    let port = Self.listPort(of: tracker)
    do {
      let read = try await Task.withTimeout(seconds: Self.trackerCheckTime) { () -> (servers: Int, listsYours: Bool) in
        var servers = 0
        var listsYours = false
        for try await listing in HotlineTrackerClient(tracker: HotlineTracker(host, port: port)).fetchServers(address: host, port: Int(port)) {
          servers += 1
          listsYours = listsYours || yours?.isListed(as: listing) == true
        }
        return (servers, listsYours)
      }
      return .online(servers: read.servers, listsYours: yours == nil ? nil : read.listsYours)
    } catch {
      return .offline(Self.trackerProblem(error))
    }
  }

  /// Why a tracker couldn't be asked for its list, as the host's told it.
  nonisolated static func trackerProblem(_ error: any Error) -> String {
    if error is TaskTimeoutError {
      return "Not responding"
    }
    var underlying: any Error = error
    if case NetSocketError.failed(let inner) = error {
      underlying = inner
    }
    if let failure = underlying as? NWError {
      switch failure {
      case .dns:
        return "Couldn't be found"
      case .posix(.ECONNREFUSED):
        return "Isn't taking connections"
      case .posix(.ETIMEDOUT):
        return "Not responding"
      case .posix(.ENETUNREACH), .posix(.EHOSTUNREACH), .posix(.ENETDOWN):
        return "Can't be reached from this network"
      default:
        break
      }
    }
    if case NetSocketError.decodeFailed = error {
      return "Didn't answer as a tracker"
    }
    return "Couldn't be reached"
  }
}

extension Server {
  /// The port a link's for: its TLS port, for a secure one, or else the server's.
  var linkPort: Int {
    self.tlsRequired ? (self.tlsPort ?? HotlinePorts.DefaultTLSPort) : self.port
  }

  /// Whether a link's server is `connected`, the one connected to, securely on `securePort` when it
  /// is: at the same address, on the port the link's for, or for the server this Mac hosts, both
  /// reaching it, however each does, as people share links to it from wherever they connected.
  @MainActor
  func isSameServer(as connected: Server, securePort: Int?) -> Bool {
    self.isSameServer(as: connected, securePort: securePort, host: .shared)
  }

  /// Whether a link's server is `connected`, as above, with `host` as the server this Mac hosts.
  /// (A default of `.shared` would be read off the main actor, as default arguments are.)
  @MainActor
  func isSameServer(as connected: Server, securePort: Int?, host: ServerHost) -> Bool {
    if self.address.caseInsensitiveCompare(connected.address) == .orderedSame {
      return self.tlsRequired ? self.linkPort == (securePort ?? connected.tlsPort ?? HotlinePorts.DefaultTLSPort) : self.port == connected.port
    }
    return host.isThisServer(linkAddress: self.address, port: self.linkPort, secure: self.tlsRequired)
      && host.isThisServer(linkAddress: connected.address, port: securePort ?? connected.port, secure: securePort != nil)
  }
}

extension HotlineServerConfiguration.Tracker {
  /// Where it is, as it's shown and typed: its name or address, with its port after a colon when
  /// it isn't the usual one, and an IPv6 address in brackets then.
  var address: String {
    guard self.port != Self.defaultPort else {
      return self.host
    }
    return self.host.contains(":") ? "[\(self.host)]:\(self.port)" : "\(self.host):\(self.port)"
  }

  /// A tracker's name or address, and its port, from what's typed, as `address` shows them: the
  /// usual port when there's none, an IPv6 address alone or in brackets, or nil, for anything
  /// that isn't one.
  static func parse(_ typed: String) -> (host: String, port: UInt16)? {
    let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    func port(_ typed: Substring) -> UInt16? {
      guard typed.allSatisfy(\.isASCII), let port = UInt16(typed), port > 0 else {
        return nil
      }
      return port
    }
    if text.hasPrefix("[") {
      guard let close = text.firstIndex(of: "]") else {
        return nil
      }
      let host = String(text[text.index(after: text.startIndex)..<close])
      let rest = text[text.index(after: close)...]
      guard IPv6Address(host) != nil else {
        return nil
      }
      if rest.isEmpty {
        return (host, Self.defaultPort)
      }
      guard rest.hasPrefix(":"), let port = port(rest.dropFirst()) else {
        return nil
      }
      return (host, port)
    }
    let colons = text.count { $0 == ":" }
    if colons > 1 {
      return IPv6Address(text) == nil ? nil : (text, Self.defaultPort)
    }
    var host = Substring(text)
    var found = Self.defaultPort
    if let colon = text.firstIndex(of: ":") {
      guard let typed = port(text[text.index(after: colon)...]) else {
        return nil
      }
      host = text[..<colon]
      found = typed
    }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
    guard host.unicodeScalars.allSatisfy(allowed.contains), host.contains(where: { $0.isLetter || $0.isNumber }) else {
      return nil
    }
    return (String(host), found)
  }
}
#endif
