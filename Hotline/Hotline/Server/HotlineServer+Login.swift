#if os(macOS)
import Foundation

extension HotlineServer {
  // MARK: - Transactions

  /// Handles one transaction from a connection, as far along as it is.
  func handle(_ transaction: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id], transaction.isReply == 0 else {
      return
    }
    self.noteHowTheyWrite(transaction, from: id)

    switch session.stage {
    case .greeting:
      return
    case .loggingIn:
      // Hotline clients log in first, so anything else is someone who isn't one.
      guard transaction.type == .login else {
        self.replyError(to: transaction, in: id, "Log in first.")
        await self.end(id, closeAtOnce: false)
        return
      }
      await self.logIn(transaction, from: id)
    case .agreeing:
      switch transaction.type {
      case .agreed:
        await self.agree(transaction, from: id)
      case .connectionKeepAlive, .getUserNameList:
        await self.handleActive(transaction, from: id)
      case .getFileNameList, .getNewsCategoryNameList, .getMessageBoard:
        // Answered, as clients wait for them, but with nothing in them until they've agreed, so
        // what's shared can't be read by someone who never shows up as on.
        self.reply(to: transaction, in: id)
      default:
        self.replyError(to: transaction, in: id, "Agree to the server's agreement first.")
      }
    case .active:
      if transaction.type != .connectionKeepAlive {
        self.noteActivity(id)
      }
      await self.handleActive(transaction, from: id)
    }
  }

  private func handleActive(_ transaction: HotlineTransaction, from id: Int) async {
    switch transaction.type {
    case .agreed:
      await self.agree(transaction, from: id)
    case .connectionKeepAlive:
      self.reply(to: transaction, in: id)
    case .sendChat:
      self.chat(transaction, from: id)
    case .sendInstantMessage:
      self.privateMessage(transaction, from: id)
    case .getUserNameList:
      self.listUsers(transaction, from: id)
    case .getClientInfoText:
      self.userInfo(transaction, from: id)
    case .setClientUserInfo:
      self.changeUserInfo(transaction, from: id)
    case .userBroadcast:
      self.broadcast(transaction, from: id)
    case .disconnectUser:
      await self.disconnectUser(transaction, from: id)
    case .inviteToNewChat:
      self.inviteToNewChat(transaction, from: id)
    case .inviteToChat:
      self.inviteToChat(transaction, from: id)
    case .rejectChatInvite:
      self.rejectChatInvite(transaction, from: id)
    case .joinChat:
      self.joinChat(transaction, from: id)
    case .leaveChat:
      self.leaveChat(transaction, from: id)
    case .setChatSubject:
      self.setChatSubject(transaction, from: id)
    case .getAccounts:
      await self.listAccounts(transaction, from: id)
    case .getUser:
      await self.openAccount(transaction, from: id)
    case .newUser:
      await self.createAccount(transaction, from: id)
    case .setUser:
      await self.changeAccount(transaction, from: id)
    case .deleteUser:
      await self.deleteAccount(transaction, from: id)
    case .updateUser:
      await self.saveAccounts(transaction, from: id)
    case .getFileNameList:
      await self.listFiles(transaction, from: id)
    case .getFileInfo:
      await self.fileInfo(transaction, from: id)
    case .setFileInfo:
      await self.setFileInfo(transaction, from: id)
    case .deleteFile:
      await self.deleteFile(transaction, from: id)
    case .newFolder:
      await self.newFolder(transaction, from: id)
    case .moveFile:
      await self.moveFile(transaction, from: id)
    case .makeFileAlias:
      self.makeFileAlias(transaction, from: id)
    case .downloadFile:
      await self.downloadFile(transaction, from: id)
    case .uploadFile:
      await self.uploadFile(transaction, from: id)
    case .killDownload:
      self.killDownload(transaction, from: id)
    case .downloadFolder:
      await self.downloadFolder(transaction, from: id)
    case .uploadFolder:
      await self.uploadFolder(transaction, from: id)
    case .getNewsCategoryNameList:
      await self.listNews(transaction, from: id)
    case .getNewsArticleNameList:
      await self.listArticles(transaction, from: id)
    case .getNewsArticleData:
      await self.readArticle(transaction, from: id)
    case .postNewsArticle:
      await self.postArticle(transaction, from: id)
    case .deleteNewsArticle:
      await self.deleteArticle(transaction, from: id)
    case .newNewsFolder:
      await self.makeNewsItem(.bundle, transaction, from: id)
    case .newNewsCategory:
      await self.makeNewsItem(.category, transaction, from: id)
    case .deleteNewsItem:
      await self.deleteNewsItem(transaction, from: id)
    case .getMessageBoard:
      await self.messageBoard(transaction, from: id)
    case .oldPostNews:
      await self.postToBoard(transaction, from: id)
    case .downloadBanner:
      self.offerBanner(transaction, from: id)
    default:
      self.replyError(to: transaction, in: id, "This server can't do that.")
    }
  }

  /// Learns from the text someone sends how they write, as it shows: UTF-8, or as a classic
  /// client, and then, once it's sure, whether that's Japanese. Once it is, their name and
  /// automatic response are read again, as they may have been read wrong before, and everyone's
  /// shown their name as it should be.
  private func noteHowTheyWrite(_ transaction: HotlineTransaction, from id: Int) {
    guard var session = self.sessions[id], session.encodingShown != .sure else {
      return
    }
    // Not the data field of a change to accounts, which is the inverted login an account had, or,
    // saving them all at once, a list of them, neither of which says how anyone writes.
    var textFields: [HotlineTransactionFieldType] = [.userName, .chatSubject, .quotingMessage, .automaticResponse]
    if transaction.type != .setUser, transaction.type != .updateUser {
      textFields.append(.data)
    }
    fields: for field in transaction.fields where textFields.contains(field.type) {
      switch HotlineTextEncoding.evidence(in: field.data) {
      case nil:
        continue
      case .utf8:
        // A classic client's text passes for UTF-8 now and then, as "Ã©" does in Mac OS Roman,
        // but never the other way around.
        guard session.encodingShown == .nothing else {
          continue
        }
        session.textEncoding = .utf8
      case .japanese:
        session.textEncoding = .shiftJIS
      case .notJapanese:
        session.textEncoding = .macOSRoman
      case .classic:
        session.textEncoding = .macOSRoman
        session.encodingShown = .classic
        continue
      }
      session.encodingShown = .sure
      break fields
    }
    guard session.encodingShown == .sure else {
      self.sessions[id] = session
      return
    }
    let before = session.name
    if session.textEncoding.isClassic {
      if let sent = session.sentName {
        let name = HotlineServerText.name(HotlineServerText.decode(sent, in: session.textEncoding, isSure: true))
        if !name.isEmpty {
          session.name = name
        }
      }
      if let response = session.automaticResponse, let original = response.original {
        let text = HotlineServerText.decode(original, in: session.textEncoding, isSure: true)
        session.automaticResponse = HotlineServerText.Said(text: text, original: original, in: session.textEncoding)
      }
    }
    self.sessions[id] = session
    if session.name != before {
      self.announceChangeSoon(of: id)
    }
  }

  /// Notes someone did something, so they're no longer idle if they were.
  private func noteActivity(_ id: Int) {
    self.sessions[id]?.lastActivity = .now
    if self.sessions[id]?.isIdle == true {
      self.sessions[id]?.isIdle = false
      self.announceChange(of: id)
    }
  }

  // MARK: - Logging In

  private func logIn(_ request: HotlineTransaction, from id: Int) async {
    guard let connection = self.sessions[id]?.connection else {
      return
    }
    let address = connection.address
    let login = HotlineServerText.deobfuscated(request.getField(type: .userLogin))?.trimmingCharacters(in: .whitespaces) ?? ""
    let password = HotlineServerText.deobfuscated(request.getField(type: .userPassword)) ?? ""
    let version = request.getField(type: .versionNumber)?.getInteger() ?? 0
    // This Mac's own Hotline, with the login the server handed it, is never turned away, however
    // anyone else coming from this Mac has done.
    let isHostLogin = connection.isLoopback && login == Self.adminLogin && self.oneTimeLogins[password].map { $0 > .now } == true

    if !isHostLogin, self.banList.contains(address) {
      self.replyError(to: request, in: id, self.bannedMessage(for: address))
      self.activity.turnedAway(address, because: .banned)
      await self.end(id, closeAtOnce: false)
      return
    }
    if !isHostLogin, self.isLockedOut(address) {
      self.replyError(to: request, in: id, "Too many failed logins. Try again in a minute.")
      self.activity.turnedAway(address, because: .lockedOut)
      await self.end(id, closeAtOnce: false)
      return
    }

    // Who they are, if they can come in. A guest is someone coming in without an account: no login
    // at all, as classic clients send for one. Anything typed is signing in to an account, checked
    // against the accounts there are, and the guest account, which only holds what guests can do,
    // isn't one anyone signs in to by name. Every login that names an account takes as long to
    // check, whether there's an account by that name or not, so how long it takes says nothing.
    // A login with control characters in it names no account, whatever's stored.
    let isWellFormed = !login.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    // Counted as a failure before the password's checked, so logins at once can't all get in
    // before any is counted. It's taken back if it's right.
    let attempt = ContinuousClock.now
    if !isHostLogin {
      for (key, _) in HotlineServerGate.counted(address) {
        self.failedLogins[key, default: []].append(attempt)
      }
    }
    var account: HotlineServerAccount?
    var verdict = Verdict.incorrect
    var isHost = false
    let isGuest = login.isEmpty
    // Whether guests can come in now, as the server takes them, with a guest account that says
    // what they can do.
    var takesGuests = false
    if isHostLogin, let expires = self.oneTimeLogins.removeValue(forKey: password), expires > .now {
      let saved = try? await self.database.account(login: Self.adminLogin)
      account = HotlineServerAccount(login: Self.adminLogin, name: saved?.name ?? "Administrator", access: .admin)
      verdict = .correct
      isHost = true
    } else if isGuest {
      // With whatever password their client sends, unless the guest account has one, or can see
      // or change accounts, which would let everyone do that.
      if self.configuration.allowsGuests, let guest = try? await self.database.account(login: Self.guestLogin) {
        account = guest
        takesGuests = true
        if Self.needsPassword(guest) && guest.password == nil {
          verdict = .incorrect
        } else if let stored = guest.password {
          verdict = await Self.verify(password, stored)
        } else {
          verdict = .correct
        }
      }
    } else if isWellFormed, let found = try? await self.database.account(login: login), found.id != HotlineServerAccount.key(for: Self.guestLogin) {
      account = found
      // One that can see or change accounts never comes in without a password, however it came
      // to have none, as from an import, and is turned away in as long as checking one would take.
      verdict = Self.needsPassword(found) ? await Self.verifyNoAccount(password) : await Self.verify(password, found.password)
    } else {
      // No account by that login: turned away, as a wrong password is, in as long.
      verdict = await Self.verifyNoAccount(password)
    }

    guard self.sessions[id]?.stage == .loggingIn else {
      return
    }
    if verdict != .incorrect || isGuest && !takesGuests {
      for (key, _) in HotlineServerGate.counted(address) {
        if let index = self.failedLogins[key]?.firstIndex(of: attempt) {
          self.failedLogins[key]?.remove(at: index)
        }
      }
    }
    switch verdict {
    case .correct:
      break
    case .busy:
      self.replyError(to: request, in: id, "The server is busy. Try again in a moment.")
      self.activity.turnedAway(address, because: .busy)
      await self.end(id, closeAtOnce: false)
      return
    case .incorrect:
      if isGuest, !takesGuests {
        self.activity.turnedAway(address, because: .noGuests)
      } else {
        // Counted by what they tried, so a run of guesses at one account shows as one.
        let tried = HotlineServerText.name(isGuest ? Self.guestLogin : login)
        self.activity.count(.failedLogin, visitor: HotlineServerVisitor.address(address), key: tried, lull: HotlineServerActivityLog.lull) { entry in
          entry.address = address
        }
      }
      self.replyError(to: request, in: id, isGuest && !takesGuests ? "This server doesn't allow guests." : "The login or password is incorrect.")
      await self.end(id, closeAtOnce: false)
      return
    }

    // The account as it is now, as it could have changed, or gone, while the password was being
    // checked.
    if !isHost, let checked = account {
      account = try? await self.database.account(login: checked.login)
      guard self.sessions[id]?.stage == .loggingIn else {
        return
      }
      // Gone, or its password changed since it was checked.
      if account == nil || account.map({ $0.password != checked.password }) == true {
        self.replyError(to: request, in: id, isGuest ? "This server doesn't allow guests." : "The login or password is incorrect.")
        await self.end(id, closeAtOnce: false)
        return
      }
    }
    // Banned, or guests turned away, while the password was being checked.
    if !isHost, self.banList.contains(address) {
      self.replyError(to: request, in: id, self.bannedMessage(for: address))
      self.activity.turnedAway(address, because: .banned)
      await self.end(id, closeAtOnce: false)
      return
    }
    if isGuest, !self.configuration.allowsGuests {
      self.replyError(to: request, in: id, "This server doesn't allow guests.")
      self.activity.turnedAway(address, because: .noGuests)
      await self.end(id, closeAtOnce: false)
      return
    }

    let access = account?.access ?? []
    let given = access.contains(.canUseAnyName) ? self.givenName(request.getField(type: .userName), from: id) : nil
    let fallback = HotlineServerText.name(account?.name ?? "").isEmpty ? "Guest" : HotlineServerText.name(account?.name ?? "")

    guard var session = self.sessions[id] else {
      return
    }
    session.userID = self.allocateUserID()
    session.name = given?.name ?? fallback
    session.sentName = given?.sent
    session.iconID = request.getField(type: .userIconID)?.getUInt16() ?? session.iconID
    session.login = account?.login ?? Self.guestLogin
    session.access = access
    session.isHost = isHost
    session.clientVersion = version
    if session.encodingShown == .nothing {
      // Classic clients from 1.5 on write Mac OS Roman. This one, which says it's 1.2.3, and
      // most others since write UTF-8, as does anyone on a secure connection, which classic
      // clients can't make, whatever version they say they are.
      session.textEncoding = version >= 150 && !session.connection.isEncrypted ? .macOSRoman : .utf8
    }
    session.stage = version >= 150 ? .agreeing : .loggingIn
    self.sessions[id] = session

    self.reply(to: request, in: id) { reply, encoding in
      reply.setFieldUInt16(type: .versionNumber, val: Self.version)
      reply.setFieldText(type: .serverName, val: self.configuration.name, encoding: encoding)
      // What it does beyond classic servers, which Hotline offers only where it's said.
      reply.setFieldUInt32(type: .serverFeatures, val: Self.features.rawValue)
    }
    self.sendAgreement(to: id)

    if version >= 150 {
      // A classic client reads the agreement first, and says when it's agreed.
      self.expire(id, ifStillAt: .agreeing, after: self.configuration.limits.agreementTimeout)
    } else {
      await self.activate(id)
    }
  }

  /// The agreement, or that there isn't one, which clients from 1.5 on wait for after logging in.
  private func sendAgreement(to id: Int) {
    guard let session = self.sessions[id] else {
      return
    }
    var agreement = self.newTransaction(.showAgreement)
    let text = self.configuration.agreement.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty || !self.configuration.showsAgreement || session.access.contains(.canSkipAgreement) {
      agreement.setFieldUInt16(type: .noServerAgreement, val: 1)
    } else {
      agreement.setFieldText(type: .data, val: HotlineServerText.lineBreaks(self.configuration.agreement, for: session.textEncoding), encoding: session.textEncoding)
    }
    self.send(agreement, to: session)
  }

  /// Someone agreed to the agreement, saying who they are as they do: a classic client is let in
  /// now, and anyone else's name, icon and options are brought up to date.
  private func agree(_ request: HotlineTransaction, from id: Int) async {
    guard var session = self.sessions[id] else {
      return
    }
    let before = (session.name, session.iconID, session.flags)
    if session.access.contains(.canUseAnyName), let given = self.givenName(request.getField(type: .userName), from: id) {
      session.name = given.name
      session.sentName = given.sent
    }
    if let icon = request.getField(type: .userIconID)?.getUInt16() {
      session.iconID = icon
    }
    if let options = request.getField(type: .options)?.getInteger() {
      session.options = HotlineUserOptions(rawValue: UInt16(truncatingIfNeeded: options))
    }
    session.automaticResponse = self.said(request.getField(type: .automaticResponse), limit: HotlineServerText.responseLimit.bytes * 2, from: id).map(Self.automaticResponse)
    self.sessions[id] = session
    self.reply(to: request, in: id)

    if session.stage == .agreeing {
      await self.activate(id)
    } else {
      if before.0 != session.name {
        self.noteRename(of: session, from: before.0)
      }
      if before != (session.name, session.iconID, session.flags) {
        self.announceChangeSoon(of: id)
      }
    }
  }

  /// Lets someone in: they're told what they can do, and everyone else that they've arrived.
  func activate(_ id: Int) async {
    guard var session = self.sessions[id] else {
      return
    }
    session.stage = .active
    session.lastActivity = .now
    session.textAllowance = HotlineServerAllowance(burst: self.configuration.limits.textBurst)
    self.sessions[id] = session
    self.userConnections[session.userID] = id

    var access = self.newTransaction(.userAccess)
    access.setFieldUInt64(type: .userAccess, val: session.access.rawValue)
    self.send(access, to: session)

    for other in self.activeSessions() where other.connection.id != id {
      self.send(self.userChange(session, for: other), to: other)
    }
    // Classic clients from 1.5.1 on learn there's a banner this way. Hotline's own asks for it.
    if session.clientVersion >= 151 {
      self.announceBanner(to: [session])
    }
    self.eventSink.yield(.personJoined(self.person(session)))

    var visit = self.entry(.visit, about: session)
    visit.iconID = session.iconID
    visit.clientVersion = session.clientVersion
    visit.isSecure = session.connection.isEncrypted
    visit.started = session.connectedAt
    visit.ended = nil
    self.sessions[id]?.visitID = self.activity.beginVisit(visit)
    self.statistics.count(\.visits)
    await self.updateTrackers()
  }

  /// Notes someone changed their name, counting changes made one soon after another together.
  func noteRename(of session: Session, from old: String) {
    self.activity.count(.renamed, visitor: session.visitor, lull: .seconds(60)) { entry in
      if entry.count == 1 {
        entry.detail = old
      }
      entry.name = session.name
      entry.address = session.connection.address
      entry.login = session.login
      entry.iconID = session.iconID
    }
  }

  // MARK: - Guessing

  /// Whether an address, or its IPv6 /64, has failed to log in too often lately, or its /48,
  /// which gets several times as many.
  private func isLockedOut(_ address: String) -> Bool {
    let now = ContinuousClock.now
    let limit = self.configuration.limits.maxFailedLogins
    return HotlineServerGate.counted(address).contains { key, share in
      self.failedLogins[key, default: []].count { now - $0 < .seconds(60) } >= limit.multipliedSaturated(by: share)
    }
  }

  enum Verdict: Equatable {
    case correct
    case incorrect
    /// Too many are being checked already, as in a flood of logins.
    case busy
  }

  /// Whether `password` is the account's, worked out on the server's threads for hashing, which
  /// only take a couple at once. An account without a password takes an empty one, and no one's
  /// password is longer than a password can be.
  static func verify(_ password: String, _ stored: HotlineServerPassword?) async -> Verdict {
    guard let stored else {
      return password.isEmpty ? .correct : .incorrect
    }
    guard password.utf8.count <= HotlineServerPassword.maximumLength else {
      return .incorrect
    }
    guard let matches = await HotlineServerWork.hash({ stored.matches(password) }) else {
      return .busy
    }
    return matches ? .correct : .incorrect
  }

  /// Takes as long as checking a password would, for a login with no account, which is incorrect
  /// whatever it is.
  static func verifyNoAccount(_ password: String) async -> Verdict {
    guard password.utf8.count <= HotlineServerPassword.maximumLength else {
      return .incorrect
    }
    let checked: Void? = await HotlineServerWork.hash { _ = HotlineServerPassword(password) }
    return checked == nil ? .busy : .incorrect
  }

  // MARK: - Starting Out

  /// Gets it ready to be looked after, whether or not it's started: the accounts every server
  /// starts with, the first time, and the bans it's kept.
  public func prepare() async throws {
    try await self.prepareAccounts()
    try await self.loadBans()
  }

  /// Makes the accounts every server starts with: the first time, `admin`, whose password no one
  /// knows until it's set, and, whenever it isn't there, `guest`, which says what guests can do,
  /// as guests all come in with it.
  public func prepareAccounts() async throws {
    if try await self.database.countAccounts() == 0 {
      var random = SystemRandomNumberGenerator()
      let unknown = Data((0..<24).map { _ in UInt8.random(in: .min ... .max, using: &random) }).base64EncodedString()
      try await self.database.insert(HotlineServerAccount(
        login: Self.adminLogin, name: "Administrator", access: .admin,
        password: HotlineServerPassword(unknown)
      ))
    }
    if try await self.database.account(login: Self.guestLogin) == nil {
      try await self.database.insert(HotlineServerAccount(login: Self.guestLogin, name: "Guest", access: .guest))
    }
  }

  /// Takes up the bans saved, dropping any that have run out, and those for now that were until
  /// it stopped, keeping those for a while, as after flooding, which go on till their time's up.
  func loadBans() async throws {
    let now = Date.now
    for ban in try await self.database.bans() {
      if let expires = ban.expires, expires <= now {
        try await self.database.removeBan(id: ban.id)
      }
    }
    self.bansForNow.removeAll { ($0.expires ?? .distantPast) <= now }
    await self.refreshBanList()
    self.eventSink.yield(.bansChanged)
  }
}
#endif
