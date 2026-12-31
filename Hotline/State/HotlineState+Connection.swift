import SwiftUI
import CoreGraphics
import NetSocket

// MARK: - Connection & Event Loop

extension HotlineState {

  // MARK: - App Nap Prevention

  #if os(macOS)
  static var activeConnectionCount = 0
  static var appNapActivity: NSObjectProtocol?

  static func connectionDidOpen() {
    self.activeConnectionCount += 1
    if self.activeConnectionCount == 1, self.appNapActivity == nil {
      self.appNapActivity = ProcessInfo.processInfo.beginActivity(
        options: .idleSystemSleepDisabled,
        reason: "Maintaining Hotline server connection"
      )
    }
  }

  static func connectionDidClose() {
    self.activeConnectionCount = max(0, self.activeConnectionCount - 1)
    if self.activeConnectionCount == 0, let activity = self.appNapActivity {
      ProcessInfo.processInfo.endActivity(activity)
      self.appNapActivity = nil
    }
  }
  #endif

  // MARK: - Presence

  #if os(macOS)
  /// Keeps the server from saying you're idle while you're at your Mac, whether or not you're doing
  /// anything in Hotline, as people take idle to mean you've stepped away.
  ///
  /// Servers say you're idle once they haven't heard from you for a while: 10 minutes on the
  /// original server, 5 on Mobius, which doesn't count keep-alives. So while you're using your Mac
  /// and Hotline hasn't said anything to the server lately, it asks for the user list, which every
  /// server counts as you doing something there. Once you've stepped away it stops, and the server
  /// says you're idle in its own time, as there's no way to say so yourself. So it does while
  /// auto-reply's on, which says you're away, even while you're at your Mac.
  func startPresence() {
    self.presenceTask?.cancel()
    self.presenceTask = Task { @MainActor [weak self] in
      var rule = PresenceRule()
      var wait = PresenceRule.checkEvery
      while !Task.isCancelled {
        try? await Task.sleep(for: wait)
        guard !Task.isCancelled, let self, let client = self.client else {
          return
        }

        let sinceActivity = await client.timeSinceActivity
        let isIdle = self.ownUser?.isIdle ?? false
        let isAway = self.automaticResponseOn
        let saysHere = rule.saysHere(
          sinceActivity: sinceActivity,
          sinceInput: MacPresence.timeSinceInput,
          isLocked: MacPresence.isLocked,
          isIdle: isIdle,
          isAway: isAway
        )
        if saysHere {
          print("HotlineState: Telling the server you're here, \(sinceActivity.formatted(.units(allowed: [.minutes, .seconds], width: .narrow))) since it last heard from you")
          try? await self.getUserList()
        }

        // Sooner while the server has you as idle, for you to be back as soon as you are, unless
        // you're away, when it's up to you.
        wait = isIdle && !isAway ? PresenceRule.checkEveryWhileIdle : PresenceRule.checkEvery
      }
    }
  }
  #endif

  // MARK: - Connection

  /// Connects to a server and logs in, over TLS when it's known to take it. See `connect(to:login:)`.
  ///
  /// - Parameter withoutEncryption: Whether to connect without TLS this once, as you can choose to
  ///   when a server that's taken it before doesn't now.
  @MainActor
  func login(server: Server, username: String, iconID: Int, withoutEncryption: Bool = false) async throws {
    print("HotlineState.login(): Starting login to \(server.address):\(server.port)")
    self.server = server
    self.username = username
    self.iconID = iconID
    self.secureConnection = nil
    self.encryptionProblem = nil
    self.connectingSecurely = false
    self.status = .connecting
    print("HotlineState.login(): Status set to connecting")

    // Show cached banner while connecting.
    self.showCachedBanner(for: server)

    // Set up chat session
    let key = self.sessionKey(for: server)
    self.chatSessionKey = key
    self.restoredChatSessionKey = nil
    self.lastPersistedMessageType = nil
    self.lastPersistedMessageDate = nil
    self.chat = []
    self.chatRenderedText = nil
    self.chatRenderedCount = 0
    self.chatScrollback = 0
    self.hasOlderChat = true
    self.isReadingBack = false
    self.newerChat = []
    self.newWhileReadingBack = 0
    self.restoreChatHistory(for: key)
    print("HotlineState.login(): Chat session set up")

    do {
      // Connect and login
      let loginInfo = HotlineLogin(
        login: server.login,
        password: server.password,
        username: username,
        iconID: UInt16(iconID)
      )

      print("HotlineState.login(): Calling HotlineClient.connect()...")
      let client = try await self.connect(to: server, login: loginInfo, withoutEncryption: withoutEncryption)
      print("HotlineState.login(): HotlineClient.connect() returned")

      // The window may have closed just as the connection finished.
      if Task.isCancelled {
        await client.disconnect()
        throw CancellationError()
      }

      self.client = client
      print("HotlineState.login(): Client stored")

      // Get server info
      print("HotlineState.login(): Getting server info...")
      if let serverInfo = await client.server {
        self.serverVersion = serverInfo.version
        self.serverFeatures = serverInfo.features
        self.supportsFileSearch = serverInfo.supportsFileSearch
        if let name = serverInfo.name {
          self.serverName = name
        }
        print("HotlineState.login(): Server info retrieved: \(self.serverTitle) v\(serverInfo.version)")
      }

      self.status = .connected
      print("HotlineState.login(): Status set to connected")

      // What people do waits for the user list, and you, to be in. See `getUserList()`.
      self.heldUserEvents = []

      // Start event loop so showAgreement and other events can flow through.
      self.startEventLoop()

      // Old servers (<150) don't use the agreement handshake, so proceed immediately.
      // For new servers, the event loop will receive showAgreement and either
      // show the agreement sheet or auto-agree.
      if self.serverVersion < 150 {
        print("HotlineState.login(): Old server, completing login immediately")
        try await self.completeLogin()
      }

    }
    catch let error where Task.isCancelled {
      // Cancelled because the window closed. A cancelled request can surface as any error
      // (even HotlineClientError.timeout), so check the task rather than the error type.
      print("HotlineState.login(): Cancelled")
      if let client = self.client {
        await client.disconnect()
        self.client = nil
      }
      self.stopDownloadingBanner()
      self.status = .disconnected
      throw error
    }
    catch let problem as ServerTrust.Problem {
      // For you to decide what to do about, rather than an error. See `encryptionProblem`.
      print("HotlineState.login(): Couldn't connect over TLS: \(problem)")
      self.secureConnection = nil
      self.stopDownloadingBanner()
      self.status = .disconnected
      self.encryptionProblem = problem
      throw problem
    }
    catch let clientError as HotlineClientError {
      switch clientError {
      case .connectionFailed(_):
        self.displayError(clientError, message: "This server appears to be offline.")
      case .loginFailed(let msg):
        self.displayError(clientError, message: msg)
      case .serverError(_, let msg):
        self.displayError(clientError, message: msg)
      default:
        self.displayError(clientError)
      }
      if let client = self.client {
        await client.disconnect()
        self.client = nil
      }
      self.stopDownloadingBanner()
      self.status = .disconnected
      throw clientError
    }
    catch {
      print("HotlineState.login(): Login failed with error: \(error)")
      if let client = self.client {
        await client.disconnect()
        self.client = nil
      }
      self.stopDownloadingBanner()
      self.status = .disconnected
      self.displayError(error)
      throw error
    }
  }

  func displayError(_ error: Error, message: String? = nil) {
    self.errorDisplayed = true
    self.errorMessage = message ?? error.localizedDescription
  }

  // MARK: - Encryption

  /// How long to wait for a TLS port that's only tried, as a tracker lists or as Mobius usually has
  /// it, to take the connection and answer as a Hotline server, before connecting without.
  static let tlsAttemptTimeout: TimeInterval = 5
  /// How many seconds to wait to reach a TLS port a tracker lists, which it's likely to be on,
  /// before connecting without: time for a lost first try to be tried again.
  static let listedTLSReachTimeout = 3
  /// How many seconds to wait to reach the TLS port Mobius usually has, which most servers don't
  /// have anything on: plenty for a server that's there, from anywhere, to answer.
  static let usualTLSReachTimeout = 1

  /// Connects to a server and logs in, over TLS when it's known to take it: when it's bookmarked to
  /// be, or once it's been connected to over TLS, which it has to be then, unless you choose
  /// otherwise. Otherwise TLS is tried first, and it's connected to without if TLS isn't there: on
  /// the port a tracker lists it with, or for a server on Hotline's usual port, on the TLS port
  /// Mobius usually has, unless that was tried lately and wasn't there. Only on Hotline's usual port,
  /// as a server on another could share its address with a different server, whose TLS port the
  /// usual one would be.
  ///
  /// The TLS connection is the one that's logged in on, rather than one to try it first, as Mobius
  /// takes only one connection from an address every two seconds, on either port. Each connection
  /// waits out the two seconds after the last, whether it was this, a check, or one turned down a
  /// moment ago, rather than being turned away, unless that one never reached the server.
  ///
  /// The server's certificate is kept once it answers as a Hotline server over TLS. Where TLS is
  /// only tried, something that takes TLS on the port but isn't a Hotline server is connected
  /// without, as if nothing were there.
  ///
  /// - Parameter trust: What's known of servers that take TLS, which tests can keep apart.
  @MainActor
  func connect(to server: Server, login: HotlineLogin, withoutEncryption: Bool, trust: ServerTrust = .shared) async throws -> HotlineClient {
    // On a port a server can be on, as a link, a bookmark, or a typed address could say any.
    guard let plainPort = HotlinePorts.connectionPort(server.port) else {
      throw HotlineClientError.invalidPort(server.port)
    }
    let willLogIn: @Sendable () async -> Void = { @MainActor [weak self] in
      self?.status = .loggingIn
    }
    let plain: () async throws -> HotlineClient = {
      try await Self.attempt(server, trust: trust) {
        try await HotlineClient.connect(host: server.address, port: plainPort, login: login, willLogIn: willLogIn)
      }
    }

    let record = trust.record(address: server.address, port: server.port)
    // A bookmark's port, as it's set, over the one it was connected to on before, over a tracker's,
    // whether it came with the server, or the server's been listed with one since.
    let required = server.tlsRequired || record != nil
    let listed = server.tlsPort ?? trust.listedTLSPort(address: server.address, port: server.port)
    let known = (server.tlsRequired ? server.tlsPort ?? HotlinePorts.DefaultTLSPort : nil) ?? record?.tlsPort ?? listed
    // Nothing known of it, on the usual port, and not tried lately.
    let guessing = known == nil
      && server.port == HotlinePorts.DefaultServerPort
      && !trust.hasNoSecurePort(address: server.address, port: server.port)
    guard !withoutEncryption, let tlsPort = known ?? (guessing ? HotlinePorts.DefaultTLSPort : nil) else {
      return try await plain()
    }
    // A TLS port no server can be on, as a link or a bookmark could say, is no reason to log in
    // without TLS where it has to be used.
    guard let port = HotlinePorts.connectionPort(tlsPort) else {
      if required {
        throw ServerTrust.Problem.unavailable(port: tlsPort)
      }
      return try await plain()
    }

    let handshake = ServerTrust.Handshake()
    let tls = trust.policy(address: server.address, port: server.port, tlsPort: tlsPort, handshake: handshake)
    // It's a Hotline server over TLS once it's answered the Hotline handshake, so its certificate's
    // kept then, before logging in, which could still be turned down.
    let address = server.address
    let serverPort = server.port
    let willLogInSecurely: @Sendable () async -> Void = {
      trust.confirm(handshake, address: address, port: serverPort, tlsPort: tlsPort)
      await willLogIn()
    }
    self.connectingSecurely = true
    do {
      let client = try await Self.attempt(server, trust: trust) {
        try await HotlineClient.connect(
          host: server.address,
          port: port,
          tls: tls,
          connectTimeout: required ? nil : Self.tlsAttemptTimeout,
          reachTimeout: required ? nil : guessing ? Self.usualTLSReachTimeout : Self.listedTLSReachTimeout,
          login: login,
          willLogIn: willLogInSecurely
        )
      }
      self.connectingSecurely = false
      if let certificate = handshake.certificate {
        self.secureConnection = ServerTrust.Connection(port: tlsPort, certificate: certificate, version: handshake.version)
      }
      print("HotlineState: Connected over \(handshake.version ?? "TLS") on port \(tlsPort), certificate for \(handshake.certificate?.name ?? "?") (\(String(describing: handshake.outcome)))")
      return client
    }
    catch {
      self.connectingSecurely = false
      if Task.isCancelled {
        throw error
      }
      if handshake.outcome == .changed, let certificate = handshake.certificate {
        throw ServerTrust.Problem.certificateChanged(certificate, port: tlsPort)
      }
      // A Hotline server answered over TLS, so whatever went wrong after, like a login that's turned
      // down, isn't for connecting without it to put right.
      if handshake.isConfirmed {
        throw error
      }
      // Nothing took TLS on the port, or what did isn't a Hotline server.
      if required {
        throw ServerTrust.Problem.unavailable(port: tlsPort)
      }

      print("HotlineState: No Hotline server over TLS on port \(tlsPort) (\(error)), connecting without")
      let client = try await plain()
      // It's there, so it's TLS that isn't, which isn't tried for it again for a while, once it's
      // sure it isn't, rather than something passing.
      if guessing, let isSure = ServerTrust.absenceIsSure(after: error, tookTLS: handshake.certificate != nil) {
        trust.noteNoSecurePort(address: server.address, port: server.port, isSure: isSure)
      }
      return client
    }
  }

  /// Makes a connection to a server, once it's been two seconds since the last one to its address,
  /// and notes when this one was, unless nothing took it, as Mobius takes only one connection from
  /// an address every two seconds.
  @MainActor
  static func attempt(_ server: Server, trust: ServerTrust = .shared, connect: () async throws -> HotlineClient) async throws -> HotlineClient {
    let wait = trust.waitBeforeConnecting(address: server.address)
    if wait > 0 {
      print("HotlineState: Waiting \(String(format: "%.1f", wait))s to connect to \(server.address), as it was just connected to")
      try await Task.sleep(for: .seconds(wait))
    }
    do {
      let client = try await connect()
      trust.noteContact(address: server.address)
      return client
    }
    catch {
      if !ServerTrust.wasNeverReached(error) {
        trust.noteContact(address: server.address)
      }
      throw error
    }
  }

  /// Where a transfer goes, as the connection it's for does: over TLS on the port after the TLS
  /// port, while it's encrypted, or the port after the server's.
  func transferEndpoint(for server: Server) -> (port: Int, tls: TLSPolicy) {
    guard let secure = self.secureConnection else {
      return (server.port, .disabled)
    }
    return (secure.port, ServerTrust.shared.policy(address: server.address, port: server.port, tlsPort: secure.port))
  }

  /// Complete the login process after agreement (or immediately if no agreement needed).
  /// Requests user list, sets status to loggedIn, and starts post-login tasks.
  @MainActor
  func completeLogin() async throws {
    // What people did while you logged in goes through once you're in, after the line saying so.
    defer {
      self.releaseHeldUserEvents()
    }

    print("HotlineState.completeLogin(): Requesting user list...")
    try await self.getUserList()

    if self.status != .loggedIn {
      self.status = .loggedIn
      print("HotlineState.completeLogin(): Status set to loggedIn")

      // Record session divider and a "joined" message for yourself.
      let divider = ChatMessage(text: "", type: .signOut, date: Date())
      self.recordChatMessage(divider)

      let username = Prefs.shared.username
      let selfUser = self.users.first(where: { $0.name == username })
      var joinedMessage = ChatMessage(text: "\(username) connected", type: .joined, date: Date())
      joinedMessage.isAdmin = selfUser?.isAdmin ?? false
      self.recordChatMessage(joinedMessage)
    }

    #if os(macOS)
    Self.connectionDidOpen()
    #endif

    if Prefs.shared.playSounds && Prefs.shared.playLoggedInSound {
      SoundEffects.play(.loggedIn)
    }

    print("HotlineState.completeLogin(): Connected to \(self.serverTitle)")

    // Defer event loop and post-login work to avoid layout recursion
    Task { @MainActor in
      guard let client = self.client else { return }

      print("HotlineState: Post-login: Starting keep-alive...")
      await client.startKeepAlive()
      #if os(macOS)
      self.startPresence()
      #endif

      if self.eventTask == nil {
        print("HotlineState: Post-login: Starting event loop...")
        self.startEventLoop()
      }

      print("HotlineState: Post-login: Sending preferences...")
      try? await self.sendUserPreferences()

      print("HotlineState: Post-login: Downloading banner...")
      self.downloadBanner()

      print("HotlineState: Post-login: Preloading files, news, and message board...")
      let _ = try? await self.getFileList()
      // If we connected via a deep link (hotline://host/section/...),
      // signal the view layer to navigate to the target section.
      if let section = self.server?.initialSection {
        let filePath = self.server?.initialFilePath
        self.server?.initialSection = nil
        self.server?.initialFilePath = nil
        self.pendingNavigation = (section: section, filePath: filePath)
      }
      try? await self.getNewsList()
      let _ = try? await self.getMessageBoard()
    }
  }

  /// Disconnect from the server (user-initiated)
  func disconnect() async {
    print("HotlineState.disconnect(): Called")
    guard let client = self.client else {
      print("HotlineState.disconnect(): No client, returning")
      return
    }

    // Stop event loop
    print("HotlineState.disconnect(): Cancelling event task...")
    self.eventTask?.cancel()
    self.eventTask = nil
    print("HotlineState.disconnect(): Event task cancelled")

    // Explicitly close the connection
    print("HotlineState.disconnect(): Calling client.disconnect()...")
    await client.disconnect()
    print("HotlineState.disconnect(): client.disconnect() returned")

    // Clean up state
    print("HotlineState.disconnect(): Calling handleConnectionClosed()...")
    self.handleConnectionClosed()
    print("HotlineState.disconnect(): disconnect() complete")
  }

  // MARK: - What Disconnecting Loses

  /// The posts being written here and not sent yet, which disconnecting clears, as a phrase like
  /// "board post" or "board post and 2 news posts". Nil when there aren't any.
  var postsBeingWritten: String? {
    var posts: [String] = []
    if !self.boardDraft.isBlank {
      posts.append("board post")
    }

    let newsPosts = self.newsDrafts.values.filter { !$0.text.isBlank }.count
    if newsPosts == 1 {
      posts.append("news post")
    }
    else if newsPosts > 1 {
      posts.append("\(newsPosts) news posts")
    }

    return posts.isEmpty ? nil : posts.joined(separator: " and ")
  }

  /// What disconnecting would lose, as a sentence for an alert, or nil when it wouldn't lose
  /// anything. Transfers already under way keep going on their own connections, so only the ones
  /// still waiting their turn count, along with posts being written.
  var disconnectLosses: String? {
    let waiting = self.queuedDownloads.count + self.queuedUploads.count
    var transfers: String? = nil
    if waiting == 1 {
      transfers = "1 waiting transfer will be cancelled"
    }
    else if waiting > 1 {
      transfers = "\(waiting) waiting transfers will be cancelled"
    }

    switch (transfers, self.postsBeingWritten) {
    case (let transfers?, let posts?):
      return "\(transfers), and the \(posts) you're writing will be lost."
    case (let transfers?, nil):
      return "\(transfers)."
    case (nil, let posts?):
      return "The \(posts) you're writing will be lost."
    case (nil, nil):
      return nil
    }
  }

  /// Handle connection closure (server-initiated or after user disconnect)
  private func handleConnectionClosed() {
    print("HotlineState: handleConnectionClosed() entered")
    guard self.client != nil else {
      print("HotlineState: handleConnectionClosed() - client already nil, returning")
      return
    }

    print("HotlineState: Handling connection closure - recording chat...")

    // Record disconnect in chat history
    if self.status == .loggedIn {
      // Record a "left" message for yourself.
      let username = Prefs.shared.username
      let selfUser = self.users.first(where: { $0.name == username })
      var leftMessage = ChatMessage(text: "\(username) disconnected", type: .left, date: Date())
      leftMessage.isAdmin = selfUser?.isAdmin ?? false
      self.recordChatMessage(leftMessage, persist: true, display: false)
    }

    print("HotlineState: Cancelling banner and downloads...")

    // Cancel file search
    self.fileSearchSession?.cancel()
    self.fileSearchSession = nil

    // Clear client reference
    self.client = nil
    self.secureConnection = nil
    self.presenceTask?.cancel()
    self.presenceTask = nil

    print("HotlineState: Resetting state properties...")

    #if os(macOS)
    if self.status.isConnected {
      Self.connectionDidClose()
    }
    #endif

    // Reset state immediately (constraint loop was caused by something else)
    self.status = .disconnected
    self.serverVersion = 123
    self.serverFeatures = []
    self.supportsFileSearch = false
    self.serverName = nil
    self.access = nil
    self.agreed = false
    self.agreementText = nil
    self.agreement = nil
    self.users = []
    self.ownUserID = nil
    self.heldUserEvents = nil
    self.privateChats = []
    self.privateChatDrafts = [:]
    self.chatPutBack = [:]
    self.boardDraft = ""
    self.newsDrafts = [:]
    self.newsArticleTexts = [:]
    self.boardPostAnnouncement?.cancel()
    self.boardPostAnnouncement = nil
    self.boardPostToReveal = nil
    self.chat = []
    self.chatRenderedText = nil
    self.chatRenderedCount = 0
    self.chatScrollback = 0
    self.hasOlderChat = true
    self.isReadingBack = false
    self.newerChat = []
    self.newWhileReadingBack = 0
    self.conversations = PrivateConversations()
    self.unreadPublicChatCount = 0
    self.unreadBoardPosts = 0
    self.messageBoard = []
    self.messageBoardLoaded = false
    self.messageBoardRefusal = nil
    self.news = []
    self.newsLoaded = false
    self.newsLookup = [:]
    self.files = []
    self.filesLoaded = false
    // Uploads and downloads still waiting their turn won't get one now, and what's waiting to be
    // told, as the Finder is of a download dropped on it, is told so.
    for upload in self.queuedUploads {
      upload.transfer.waiting = false
      upload.transfer.failed = true
    }
    self.queuedUploads = []
    for download in self.queuedDownloads {
      download.transfer.waiting = false
      download.transfer.failed = true
      download.finished?(HotlineClientError.notConnected)
    }
    self.queuedDownloads = []
    self.pendingNavigation = nil
    self.accounts = []
    self.accountsLoaded = false
    // The server stays in the connect form, and so does its banner: the one cached for it, or the
    // default if it couldn't be kept.
    self.stopDownloadingBanner()
    if let server = self.server {
      self.previewBanner(for: server)
    }

    print("HotlineState: Resetting file search...")
    self.resetFileSearchState()

    self.chatSessionKey = nil
    self.restoredChatSessionKey = nil
    self.lastPersistedMessageType = nil

    print("HotlineState: Disconnected")
  }

  // MARK: - Banner

  /// Downloads the server's banner, and caches it for next time. While connecting, the toolbar
  /// shows the banner cached from last time, so this only changes what's on screen when the server
  /// has a new banner (which fades in) or no longer has one (back to the default).
  @MainActor
  func downloadBanner(force: Bool = false) {
    guard self.serverVersion >= 150 else {
      return
    }

    if force {
      self.bannerDownloadTask?.cancel()
      self.bannerDownloadTask = nil
    }
    else if self.bannerDownloadTask != nil || self.bannerDownloaded {
      return
    }

    let task = Task { @MainActor [weak self] in
      defer {
        self?.bannerDownloadTask = nil
      }

      guard let self,
            let client = self.client,
            let server = self.server else {
        return
      }

      // An error reply means the server has no banner. Anything else, like a timeout, might be
      // temporary, so keep showing the cached banner.
      let transfer: (referenceNumber: UInt32, transferSize: UInt32)?
      do {
        transfer = try await client.downloadBanner()
      }
      catch HotlineClientError.serverError {
        transfer = nil
      }
      catch {
        print("HotlineState: Banner request failed: \(error)")
        return
      }

      guard let transfer else {
        print("HotlineState: Server has no banner")
        await self.forgetBanner(for: server)
        return
      }

      print("HotlineState: Banner download info - reference: \(transfer.referenceNumber), transferSize: \(transfer.transferSize)")

      let endpoint = self.transferEndpoint(for: server)
      let previewClient = HotlineFilePreviewClient(
        fileName: "banner",
        address: server.address,
        port: endpoint.port,
        tls: endpoint.tls,
        reference: transfer.referenceNumber,
        size: transfer.transferSize
      )

      let downloadURL: URL
      let data: Data
      do {
        downloadURL = try await previewClient.preview()
        data = try Data(contentsOf: downloadURL)
      }
      catch {
        print("HotlineState: Banner download failed: \(error)")
        previewClient.cleanup()
        return
      }

      print("HotlineState: Banner download complete, data size: \(data.count) bytes")
      await self.useBanner(data, at: downloadURL, discard: { previewClient.cleanup() }, for: server)
    }

    self.bannerDownloadTask = task
  }

  /// Shows a banner, kept for next time, in place of whatever's showing, which the toolbar fades
  /// from, unless it's the same banner as last time, which is already showing. `fileURL` has it too,
  /// for when it can't be kept, as one too big for the cache, and `discard` deletes that file, when
  /// it isn't what's shown. One that isn't an image is forgotten, as the server's having no banner is.
  @MainActor
  private func useBanner(_ data: Data, at fileURL: URL, discard: @escaping () -> Void, for server: Server) async {
    // Keep it for next time. When it's the same banner as last time, this is the file that's
    // already showing.
    let cachedURL = await BannerCache.shared.store(data, forAddress: server.address, port: server.port)
    if cachedURL != nil {
      discard()
    }
    let bannerURL = cachedURL ?? fileURL

    guard !Task.isCancelled, self.client != nil else {
      if cachedURL == nil {
        discard()
      }
      return
    }
    self.bannerDownloaded = true

    // The same banner as last time is the one already showing, so nothing changes on screen.
    guard bannerURL.path(percentEncoded: false) != self.bannerFileURL?.path(percentEncoded: false) else {
      return
    }

    guard let banner = await Self.loadBanner(at: bannerURL) else {
      print("HotlineState: Banner isn't an image that can be shown")
      if cachedURL == nil {
        discard()
      }
      await self.forgetBanner(for: server)
      return
    }

    guard !Task.isCancelled, self.client != nil else {
      if cachedURL == nil {
        discard()
      }
      return
    }

    // In place of the cached banner, if one was showing. The toolbar fades between them.
    self.showBanner(banner, temporary: cachedURL == nil)
  }

  /// A banner the server says it has, while connected, or with its agreement: asked for again, as
  /// at login, from the web address it gives, or as it sent it. One to ask for before you're logged
  /// in is left to login, which asks for it anyway.
  @MainActor
  func handleServerBanner(_ banner: HotlineServerBanner) {
    switch banner {
    case .download:
      guard self.status == .loggedIn else {
        return
      }
      self.downloadBanner(force: true)
    case .data(let data):
      self.showServerBanner { data }
    case .url(let url):
      self.showServerBanner { try await Self.fetchBanner(from: url) }
    }
  }

  /// Shows a banner that isn't downloaded from the server, in place of any that is, and of the one
  /// at login, which it's newer than.
  @MainActor
  private func showServerBanner(_ load: @escaping @Sendable () async throws -> Data) {
    self.bannerDownloadTask?.cancel()
    self.bannerDownloadTask = Task { @MainActor [weak self] in
      defer {
        self?.bannerDownloadTask = nil
      }
      guard let self, let server = self.server else {
        return
      }
      let data: Data
      do {
        data = try await load()
      }
      catch {
        print("HotlineState: Banner couldn't be fetched: \(error)")
        return
      }
      // In a file of its own too, for when it's too big to keep.
      let fileURL = HotlineFilePreviewClient.downloadURL(for: "banner", fileType: nil)
      do {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL)
      }
      catch {
        print("HotlineState: Banner couldn't be saved: \(error)")
        return
      }
      guard !Task.isCancelled else {
        HotlineFilePreviewClient.removeDownload(at: fileURL)
        return
      }
      await self.useBanner(data, at: fileURL, discard: { HotlineFilePreviewClient.removeDownload(at: fileURL) }, for: server)
    }
  }

  /// A banner at a web address, if it's an image no bigger than one's kept, from an https address,
  /// as the app loads nothing insecurely.
  nonisolated private static func fetchBanner(from url: URL) async throws -> Data {
    var request = URLRequest(url: url)
    request.timeoutInterval = 20
    let (data, response) = try await URLSession.shared.data(for: request)
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      throw URLError(.badServerResponse)
    }
    guard !data.isEmpty, data.count <= 4 * 1024 * 1024 else {
      throw URLError(.dataLengthExceedsMaximum)
    }
    return data
  }

  /// Shows the banner cached from an earlier visit to the server, if there is one.
  @MainActor
  private func showCachedBanner(for server: Server) {
    self.bannerCacheTask?.cancel()
    self.bannerCacheTask = Task { @MainActor [weak self] in
      guard let fileURL = await BannerCache.shared.banner(forAddress: server.address, port: server.port),
            // Already showing, from typing the server in.
            fileURL != self?.bannerFileURL,
            let banner = await Self.loadBanner(at: fileURL),
            let self,
            !Task.isCancelled,
            // The download is newer. It can't normally finish first, but if it did, it wins.
            !self.bannerDownloaded else {
        return
      }
      self.showBanner(banner)
    }
  }

  /// Before connecting, the banner cached from an earlier visit to the server in the connect form,
  /// or the default banner if there isn't one, so the banner follows what's typed or chosen.
  @MainActor
  func previewBanner(for server: Server) {
    guard self.status == .disconnected else {
      return
    }
    self.bannerCacheTask?.cancel()
    self.bannerCacheTask = Task { @MainActor [weak self] in
      // A moment after typing stops, rather than on the way through each keystroke.
      try? await Task.sleep(for: .milliseconds(120))
      guard !Task.isCancelled else {
        return
      }
      let fileURL = server.address.isEmpty ? nil : await BannerCache.shared.banner(forAddress: server.address, port: server.port)
      guard let self, !Task.isCancelled, self.status == .disconnected else {
        return
      }
      guard let fileURL else {
        self.hideBanner()
        return
      }
      guard fileURL != self.bannerFileURL,
            let banner = await Self.loadBanner(at: fileURL),
            !Task.isCancelled,
            self.status == .disconnected else {
        return
      }
      self.showBanner(banner)
    }
  }

  /// For a connection that doesn't go through: stops downloading the banner, but keeps the one
  /// cached for the server, which is still in the connect form. One that came with the connection
  /// and couldn't be cached goes with it.
  @MainActor
  private func stopDownloadingBanner() {
    self.bannerDownloadTask?.cancel()
    self.bannerDownloadTask = nil
    self.bannerDownloaded = false
    if self.bannerTemporaryFileURL != nil {
      self.hideBanner()
    }
  }

  /// For a server that no longer has a banner, or has one that can't be shown: forgets the cached
  /// one and goes back to the default.
  @MainActor
  private func forgetBanner(for server: Server) async {
    await BannerCache.shared.removeBanner(forAddress: server.address, port: server.port)
    guard !Task.isCancelled, self.client != nil else {
      return
    }
    self.bannerDownloaded = true
    self.hideBanner()
  }

  /// A banner ready to show, with the colors the toolbar takes from it.
  struct LoadedBanner {
    let fileURL: URL
    let format: Data.ImageFormat
    #if os(macOS)
    let image: NSImage
    let colors: ColorArt?
    #elseif os(iOS)
    let image: UIImage
    #endif
  }

  /// Reads and decodes a banner and works out its colors, off the main thread. Nil if it isn't an
  /// image.
  nonisolated static func loadBanner(at fileURL: URL) async -> LoadedBanner? {
    await Task.detached(priority: .userInitiated) {
      guard let data = try? Data(contentsOf: fileURL) else {
        return nil
      }
      #if os(macOS)
      guard let image = NSImage(data: data) else {
        return nil
      }
      return LoadedBanner(fileURL: fileURL, format: data.detectedImageFormat, image: image, colors: ColorArt.analyze(image: image))
      #elseif os(iOS)
      guard let image = UIImage(data: data) else {
        return nil
      }
      return LoadedBanner(fileURL: fileURL, format: data.detectedImageFormat, image: image)
      #endif
    }.value
  }

  /// Shows a banner in place of whatever was showing. A temporary banner's file is deleted once
  /// it's replaced or the connection ends.
  @MainActor
  private func showBanner(_ banner: LoadedBanner, temporary: Bool = false) {
    let previousTemporaryFileURL = self.bannerTemporaryFileURL

    // Set all banner properties together so SwiftUI coalesces into one layout pass
    self.bannerImageFormat = banner.format
    self.bannerFileURL = banner.fileURL
    #if os(macOS)
    self.bannerImage = Image(nsImage: banner.image)
    self.bannerColors = banner.colors
    #elseif os(iOS)
    self.bannerImage = banner.image
    #endif

    self.bannerTemporaryFileURL = temporary ? banner.fileURL : nil
    if let previousTemporaryFileURL, previousTemporaryFileURL != banner.fileURL {
      HotlineFilePreviewClient.removeDownload(at: previousTemporaryFileURL)
    }
  }

  @MainActor
  private func hideBanner() {
    self.bannerImageFormat = .unknown
    self.bannerFileURL = nil
    self.bannerImage = nil
    #if os(macOS)
    self.bannerColors = nil
    #endif

    if let temporaryFileURL = self.bannerTemporaryFileURL {
      self.bannerTemporaryFileURL = nil
      HotlineFilePreviewClient.removeDownload(at: temporaryFileURL)
    }
  }

  // MARK: - Event Loop

  func startEventLoop() {
    print("HotlineState.startEventLoop(): Called")
    guard let client = self.client else {
      print("HotlineState.startEventLoop(): No client, returning")
      return
    }

    print("HotlineState.startEventLoop(): Creating event loop task")
    self.eventTask = Task { @MainActor [weak self, client] in
      guard let self else {
        print("HotlineState.startEventLoop(): Self is nil in task, exiting")
        return
      }

      print("HotlineState.startEventLoop(): Event loop started, awaiting events...")
      for await event in client.events {
        print("HotlineState.startEventLoop(): Received event: \(event)")
        self.handleEvent(event)
      }

      // Event stream ended - server disconnected us
      print("HotlineState.startEventLoop(): Event stream ended, calling handleConnectionClosed()...")
      self.handleConnectionClosed()
      print("HotlineState.startEventLoop(): handleConnectionClosed() returned, event loop task complete")
    }
    print("HotlineState.startEventLoop(): Event loop task created")
  }

  @MainActor
  private func handleEvent(_ event: HotlineEvent) {
    switch event {
    case .chatMessage(let text):
      self.handleChatMessage(text)

    case .userChanged(let user):
      self.handleUserChanged(user)

    case .userDisconnected(let userID):
      self.handleUserDisconnected(userID)

    case .serverMessage(let message):
      self.handleServerMessage(message)

    case .chatNotSent(let text, let chatID, let reason):
      self.handleChatNotSent(text, chatID: chatID, reason: reason)

    case .privateMessage(let userID, let name, let message, let quoting, let kind):
      self.handlePrivateMessage(userID: userID, name: name, message: message, quoting: quoting, kind: kind)

    case .newsPost(let message):
      self.handleNewsPost(message)

    case .showAgreement(let text):
      if let text {
        // Server has agreement text — show the sheet
        self.agreementText = text
        self.agreement = text
      } else if self.status != .loggedIn {
        // No agreement required — auto-agree and complete login
        Task {
          do {
            try await self.sendAgree()
          } catch {
            print("HotlineState: Auto-agree failed: \(error)")
          }
        }
      }

    case .userAccess(let options):
      self.access = options
      print("HotlineState: Got access options")
      HotlineUserAccessOptions.printAccessOptions(options)

    case .disconnectMessage(let message):
      print("HotlineState: Server sent disconnect message: \(message)")
      self.disconnectMessage = message

      #if os(macOS)
      // Clicked, it brings the window forward, where the message waits too.
      if Prefs.shared.showDisconnectNotifications {
        // Said, as their message alone could be anything.
        let body = message.isBlank ? "You were disconnected." : "You were disconnected: “\(message.trimmingCharacters(in: .whitespacesAndNewlines))”"
        self.notify("disconnected", body: body, userInfo: ["type": "disconnected"])
      }
      #endif

    case .chatInvitation(let chatID, let userID, let name, let subject):
      self.handleChatInvitation(chatID: chatID, userID: userID, name: name, subject: subject)

    case .privateChatMessage(let chatID, let text):
      self.handlePrivateChatMessage(chatID: chatID, text: text)

    case .privateChatUserChanged(let chatID, let user):
      self.handlePrivateChatUserChanged(chatID: chatID, user: user)

    case .privateChatUserLeft(let chatID, let userID):
      self.handlePrivateChatUserLeft(chatID: chatID, userID: userID)

    case .privateChatSubject(let chatID, let subject):
      self.handlePrivateChatSubject(chatID: chatID, subject: subject)

    case .downloadQueued(let reference, let position):
      self.handleDownloadQueued(reference: reference, position: position)

    case .serverBanner(let banner):
      self.handleServerBanner(banner)
    }
  }
}

// MARK: - Presence

/// When to tell a server you're here, so it doesn't say you're idle while you're at your Mac.
struct PresenceRule {
  /// How often to see whether to.
  static let checkEvery: Duration = .seconds(15)

  /// How often while the server has you as idle, so you're back about as soon as you touch the
  /// Mac. Seeing is only asking the Mac and the client, which is nothing much; nothing's sent to the
  /// server until you're back.
  static let checkEveryWhileIdle: Duration = .seconds(5)

  /// How long a server can go without hearing from you while you're at your Mac: well within the
  /// 5 minutes Mobius gives, even with checks put off a while in the background.
  static let usualInterval: Duration = .seconds(180)

  /// The shortest it's made for a server that's quicker to say you're idle than that.
  static let shortestInterval: Duration = .seconds(60)

  /// How long a server can go without hearing from you, made shorter for one that says you're idle
  /// sooner.
  private(set) var interval = Self.usualInterval

  /// Whether the server had you as idle the last time.
  private var wasIdle = false

  /// Whether it's said you're here because the server had you as idle, and the server hasn't said
  /// otherwise since.
  private var answeredIdle = false

  /// Whether to tell the server you're here now.
  ///
  /// - Parameters:
  ///   - sinceActivity: How long since the server last heard from you.
  ///   - sinceInput: How long since the Mac was last used.
  ///   - isLocked: Whether its screen is locked.
  ///   - isIdle: Whether the server has you as idle.
  ///   - isAway: Whether you've said you're away, with auto-reply.
  mutating func saysHere(sinceActivity: Duration, sinceInput: Duration, isLocked: Bool, isIdle: Bool, isAway: Bool) -> Bool {
    let wentIdle = isIdle && !self.wasIdle
    self.wasIdle = isIdle
    if !isIdle {
      self.answeredIdle = false
    }

    // Not while you're away, for the server to say so, or once you've stepped away, or haven't used
    // the Mac since the server last heard from you.
    guard !isAway, !isLocked, sinceInput < sinceActivity else {
      return false
    }

    // Idle there though you're here, as when you come back. Only once, as a server that doesn't
    // count the user list as doing something would have it over and over. And not just after you
    // did something, which the server may not have answered yet.
    if isIdle && !self.answeredIdle && sinceActivity >= .seconds(30) {
      self.answeredIdle = true
      // Said sooner than expected, while you were here: a server quicker to say so than Mobius.
      if wentIdle && sinceActivity < self.interval {
        self.interval = max(Self.shortestInterval, sinceActivity - .seconds(60))
      }
      return true
    }

    return sinceActivity >= self.interval
  }
}

#if os(macOS)
/// Whether you're at your Mac, as far as the Mac knows.
enum MacPresence {
  /// How long since the Mac was last used, with a key, the mouse, the trackpad or the like, in any
  /// app.
  static var timeSinceInput: Duration {
    // Any kind, as `kCGAnyInputEventType` is, which Swift doesn't have a name for.
    let anyInput = CGEventType(rawValue: ~0)!
    return .seconds(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput))
  }

  /// Whether the screen's locked, or someone else is using the Mac, switched to as another user.
  static var isLocked: Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
      return false
    }
    if session["CGSSessionScreenIsLocked"] as? Bool == true {
      return true
    }
    return session[kCGSessionOnConsoleKey] as? Bool == false
  }
}
#endif
