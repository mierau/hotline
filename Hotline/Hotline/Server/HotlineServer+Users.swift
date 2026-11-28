#if os(macOS)
import Foundation

extension HotlineServer {
  // MARK: - Who's Here

  func listUsers(_ request: HotlineTransaction, from id: Int) {
    let users = self.activeSessions()
    self.reply(to: request, in: id) { reply, encoding in
      for user in users {
        reply.setFieldData(type: .userNameWithInfo, val: user.record(for: encoding))
      }
    }
  }

  /// What's known about someone, for those who can see it, or anyone asking about themselves.
  func userInfo(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id],
          let userID = request.getField(type: .userID)?.getUInt16() else {
      return
    }
    guard session.access.contains(.canGetClientInfo) || userID == session.userID else {
      self.replyError(to: request, in: id, "You can't see other people's details on this server.")
      return
    }
    guard let target = self.session(forUser: userID) else {
      self.replyError(to: request, in: id, "They aren't on the server anymore.")
      return
    }

    let since = target.connectedAt.formatted(date: .abbreviated, time: .shortened)
    var lines = [
      "Name: \(target.shownName)",
      "Account: \(target.login ?? Self.guestLogin)",
      "Address: \(target.connection.address)",
      "Connected: \(since)",
      "Encrypted: \(target.connection.isEncrypted ? "Yes" : "No")",
      "Client version: \(target.clientVersion)",
    ]
    if target.isIdle {
      lines.append("Idle")
    }
    if let response = target.automaticResponse, target.options.contains(.automaticResponse), !response.isEmpty {
      lines.append("Away: \(self.hidingWords(response.text))")
    }
    // What they're downloading and uploading, as classic servers list it, though not what's in a
    // drop box, for someone who can't see into them, unless it's their own.
    if let owner = self.userConnections[userID] {
      lines += self.transferLines(for: owner, seesInsideDropBoxes: session.access.contains(.canViewDropBoxes) || userID == session.userID)
    }
    let text = lines.joined(separator: "\r")
    self.reply(to: request, in: id) { reply, encoding in
      reply.setFieldData(type: .userName, val: Data(target.spokenName.bytes(for: encoding)))
      reply.setFieldText(type: .data, val: HotlineServerText.lineBreaks(text, for: encoding), encoding: encoding)
    }
  }

  /// Someone changed their name, icon, or what they take: everyone sees it.
  func changeUserInfo(_ request: HotlineTransaction, from id: Int) {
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
    if let response = request.getField(type: .automaticResponse) {
      session.automaticResponse = self.said(response, limit: HotlineServerText.responseLimit.bytes * 2, from: id).map(Self.automaticResponse)
    }
    self.sessions[id] = session
    if before.0 != session.name, session.stage == .active {
      self.noteRename(of: session, from: before.0)
    }
    if before != (session.name, session.iconID, session.flags) {
      self.announceChangeSoon(of: id)
    }
  }

  /// An automatic response as it's kept: tidied, and not too long, as it goes to everyone who
  /// sends a message.
  static func automaticResponse(_ said: HotlineServerText.Said) -> HotlineServerText.Said {
    let limit = HotlineServerText.responseLimit
    return HotlineServerText.fitting(HotlineServerText.text(said, limit: limit.bytes * 2), characters: limit.characters, bytes: limit.bytes)
  }

  // MARK: - Messages

  /// A private message, delivered unless the person doesn't take them, with their automatic
  /// response sent back if they're away.
  func privateMessage(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id],
          let userID = request.getField(type: .userID)?.getUInt16() else {
      return
    }
    guard session.access.contains(.canSendMessages) else {
      self.replyError(to: request, in: id, "You can't send private messages on this server.")
      return
    }
    guard let target = self.session(forUser: userID) else {
      self.replyError(to: request, in: id, "They aren't on the server anymore.")
      return
    }
    guard !target.options.contains(.refusePrivateMessages) else {
      self.replyError(to: request, in: id, "\(target.shownName) isn't accepting private messages.")
      return
    }
    // Paid for by what was sent, before any work's done with it.
    let limit = HotlineServerText.messageLimit
    let sent = (request.getField(type: .data)?.data.count ?? 0) + (request.getField(type: .quotingMessage)?.data.count ?? 0)
    guard self.takeText(min(sent, limit), from: id) else {
      self.replyError(to: request, in: id, Self.refusal(wait: self.textWait(min(sent, limit), from: id)))
      self.noteRefused(session)
      return
    }
    let text = self.hidingWords(HotlineServerText.text(self.said(request.getField(type: .data), limit: limit, from: id) ?? HotlineServerText.Said(""), limit: limit))
    let quoting = self.said(request.getField(type: .quotingMessage), limit: limit, from: id).map { self.hidingWords(HotlineServerText.text($0, limit: limit)) }

    var message = self.newTransaction(.serverMessage)
    message.setFieldUInt16(type: .userID, val: session.userID)
    message.setFieldData(type: .userName, val: Data(session.spokenName.bytes(for: target.textEncoding)))
    message.setFieldData(type: .data, val: Data(text.bytes(for: target.textEncoding)))
    message.setFieldUInt16(type: .options, val: 1)
    if let quoting, !quoting.isEmpty {
      message.setFieldData(type: .quotingMessage, val: Data(quoting.bytes(for: target.textEncoding)))
    }
    self.send(message, to: target)
    self.reply(to: request, in: id)
    // How many, never what, or to whom.
    self.statistics.count(\.privateMessages)
    self.activity.count(.privateMessages, visitor: session.visitor, lull: Self.messagesLull) { entry in
      entry.name = session.name
      entry.address = session.connection.address
      entry.login = session.login
    }

    if target.options.contains(.automaticResponse), let response = target.automaticResponse, !response.isEmpty {
      var away = self.newTransaction(.serverMessage)
      away.setFieldUInt16(type: .userID, val: target.userID)
      away.setFieldData(type: .userName, val: Data(target.spokenName.bytes(for: session.textEncoding)))
      away.setFieldData(type: .data, val: Data(self.hidingWords(response).bytes(for: session.textEncoding)))
      away.setFieldUInt16(type: .options, val: 4)
      self.send(away, to: session)
    }
  }

  /// How long someone can go between private messages, or invitations, and still have them
  /// counted as one run of them.
  static let messagesLull: Duration = .seconds(1_800)

  /// A message to everyone, from someone who can send them.
  func broadcast(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id] else {
      return
    }
    guard session.access.contains(.canBroadcast) else {
      self.replyError(to: request, in: id, "You can't send broadcasts on this server.")
      return
    }
    // Paid for like anything else said to others, though it's to everyone.
    let limit = HotlineServerText.messageLimit
    guard self.takeText(min(request.getField(type: .data)?.data.count ?? 0, limit), from: id) else {
      self.replyError(to: request, in: id, Self.refusal(wait: self.textWait(min(request.getField(type: .data)?.data.count ?? 0, limit), from: id)))
      self.noteRefused(session)
      return
    }
    let text = HotlineServerText.text(self.said(request.getField(type: .data), limit: limit, from: id) ?? HotlineServerText.Said(""), limit: limit)
    guard !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return
    }
    for recipient in self.activeSessions() {
      self.tell(recipient.connection.id, text)
    }
    self.reply(to: request, in: id)
    self.activity.note(self.entry(.broadcast, about: session, detail: HotlineServerText.kept(text.text)))
  }

  // MARK: - Disconnecting

  /// Disconnects someone, and bans them, for a while or for good, if that's asked.
  func disconnectUser(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id],
          let userID = request.getField(type: .userID)?.getUInt16() else {
      return
    }
    guard session.access.contains(.canDisconnectUsers) else {
      self.replyError(to: request, in: id, "You can't disconnect people on this server.")
      return
    }
    guard let target = self.session(forUser: userID) else {
      self.replyError(to: request, in: id, "They aren't on the server anymore.")
      return
    }
    guard !target.access.contains(.cantBeDisconnected) else {
      self.replyError(to: request, in: id, "\(target.shownName) can't be disconnected.")
      return
    }

    let banning = request.getField(type: .options)?.getInteger().flatMap { HotlineUserDisconnectOptions(rawValue: UInt16(truncatingIfNeeded: $0)) }
    // A ban shuts out everyone where they are, which can't include anyone who can't be
    // disconnected.
    let group = HotlineServerGate.group(of: target.connection.address)
    if banning != nil, !target.connection.isLoopback, self.sessions.values.contains(where: { other in
      other.connection.id != target.connection.id && other.access.contains(.cantBeDisconnected)
        && HotlineServerGate.group(of: other.connection.address) == group
    }) {
      self.replyError(to: request, in: id, "\(target.shownName) can't be banned, because someone else at the same address can't be disconnected.")
      return
    }
    self.reply(to: request, in: id)
    if banning != nil, target.connection.isLoopback {
      self.tell(id, "\(target.shownName) is on the server's own Mac, which can't be banned, so they were only disconnected.", fromServer: true)
    }
    // For as long as Hotline asks, as it does of a server that says it can be asked, or else for
    // classic servers' 30 minutes.
    let length = banning == .temporarilyBan ? request.getField(type: .banLength)?.getInteger().map { Self.banLength(.seconds($0)) } : nil
    await self.remove(target, by: session, banning: banning, for: length, because: banning == nil ? nil : self.reason(in: request, banning: target, from: id))
  }

  /// Why someone's banned, as an admin's client sends it with the ban, in its data field, which
  /// classic servers keep with it. Classic clients, and Hotline, send who it is there, which says
  /// nothing more, so that's no reason.
  private func reason(in request: HotlineTransaction, banning target: Session, from id: Int) -> String? {
    guard let said = HotlineServerBan.reason(self.said(request.getField(type: .data), limit: HotlineServerBan.reasonLimit * 4, from: id)?.text) else {
      return nil
    }
    let isTheirName = [target.name, target.shownName].contains { $0.compare(said, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }
    return isTheirName ? nil : said
  }

  /// Bans someone the server's host chose, for `length`, or for good without one, for `reason`,
  /// which they're told, disconnecting them.
  public func ban(personID: UInt16, for length: Duration?, reason: String? = nil) async {
    guard let target = self.session(forUser: personID) else {
      return
    }
    await self.remove(target, by: nil, banning: length == nil ? .permanentlyBan : .temporarilyBan, for: length.map(Self.banLength), because: HotlineServerBan.reason(reason))
    await self.writeActivity()
  }

  /// Bans whoever's come from `address`, for `length`, or for good without one, as the host
  /// chose, for `reason`, whether or not they're on, as `visitor`, which is who it's noted as being
  /// about. Anyone on from there is disconnected, and told why. This Mac is never banned.
  public func ban(visitor: HotlineServerVisitor.ID, address: String, name: String?, for length: Duration?, reason: String? = nil) async {
    guard !HotlineServerGate.isLoopback(address) else {
      return
    }
    let length = length.map(Self.banLength)
    let reason = HotlineServerBan.reason(reason)
    let banned = HotlineServerGate.group(of: address)
    if let on = self.sessions.values.first(where: { $0.stage == .active && !$0.isHost && HotlineServerGate.group(of: $0.connection.address) == banned }) {
      await self.remove(on, by: nil, banning: length == nil ? .permanentlyBan : .temporarilyBan, for: length, as: visitor, because: reason)
    } else {
      await self.keep(HotlineServerBan(address: banned, name: name, reason: reason), for: length)
      self.eventSink.yield(.bansChanged)
      self.activity.note(HotlineServerActivity(
        kind: length == nil ? .bannedForGood : .bannedForAWhile, visitor: visitor, name: name,
        address: address, detail: length.map(Self.banDetail), actor: HotlineServerVisitor.host
      ))
    }
    await self.writeActivity()
  }

  /// Keeps where `ban` is out for `length`, or for good without one. One no longer than classic
  /// servers' own temporary ban is kept in memory, as theirs is; anything longer is saved, so a
  /// restart doesn't end it early.
  private func keep(_ ban: HotlineServerBan, for length: Duration?) async {
    var ban = ban
    guard let length else {
      self.banList.insert(ban.address)
      _ = try? await self.database.add(ban)
      return
    }
    let ends = Self.banEnds(after: length)
    ban.expires = ends.date
    self.banList.insert(ban.address, until: ends.until)
    if length > Self.temporaryBan {
      _ = try? await self.database.add(ban)
    } else {
      self.noteBanForNow(ban)
    }
  }

  /// A ban for a while, kept from a minute, as less is no ban, to a year, as more is for good.
  static func banLength(_ asked: Duration) -> Duration {
    min(max(asked, .seconds(60)), .seconds(365 * 86_400))
  }

  /// When a ban for `length` made now ends, as the ban list keeps it, and as it's shown.
  static func banEnds(after length: Duration) -> (until: ContinuousClock.Instant, date: Date) {
    (.now + length, .now.addingTimeInterval(TimeInterval(length.components.seconds)))
  }

  /// How long a ban for a while is, in seconds, as it's noted.
  static func banDetail(_ length: Duration) -> String {
    String(length.components.seconds)
  }

  /// How long a ban is, as whoever's banned is told: whole weeks, days or hours when it's that,
  /// or else minutes, as in "30 minutes", "1 day" or "2 weeks".
  static func banLengthText(_ length: Duration) -> String {
    let seconds = max(60, Int(length.components.seconds))
    for (unit, size) in [("week", 604_800), ("day", 86_400), ("hour", 3_600)] where seconds % size == 0 {
      let count = seconds / size
      return count == 1 ? "1 \(unit)" : "\(count) \(unit)s"
    }
    let minutes = (seconds + 59) / 60
    return minutes == 1 ? "1 minute" : "\(minutes) minutes"
  }

  /// Whether connections from `address` are turned away, as it, or its network, is banned.
  public nonisolated func isBanned(_ address: String) -> Bool {
    self.banList.contains(address)
  }

  /// Disconnects someone, banning where they're from, if that's asked.
  ///
  /// - Parameters:
  ///   - admin: Who did it, or nil for the host, in the app.
  ///   - asking: How long a temporary ban's for, or nil for classic servers' `temporaryBan`.
  ///   - visitor: Who it's noted as being about, when it isn't who they are now.
  ///   - why: Why they're banned, as whoever banned them wrote it, which they're told, and is
  ///     kept with the ban.
  private func remove(_ target: Session, by admin: Session?, banning asked: HotlineUserDisconnectOptions?, for asking: Duration? = nil, as visitor: HotlineServerVisitor.ID? = nil, because why: String? = nil) async {
    let address = target.connection.address
    // This Mac is never banned, which would shut out its own Hotline, and anyone it passes
    // connections along from. They're only disconnected.
    let banning = target.connection.isLoopback ? nil : asked
    // An IPv6 address is banned by its network, which one machine usually has the whole of.
    let banned = HotlineServerGate.group(of: address)
    // By an admin, or the host, in the app or in this Mac's own Hotline, which is no one else.
    let by = admin.flatMap { $0.isHost ? nil : $0 }
    let ban = HotlineServerBan(address: banned, name: target.name, login: target.login, reason: why, bannedBy: by?.name, bannedByLogin: by?.login)
    // For a while: as long as was asked, or as classic servers have it.
    let length = asking ?? Self.temporaryBan
    switch banning {
    case .temporarilyBan:
      await self.keep(ban, for: length)
      self.eventSink.yield(.bansChanged)
    case .permanentlyBan:
      await self.keep(ban, for: nil)
      self.eventSink.yield(.bansChanged)
    case nil:
      break
    }

    // Who did it, for how long, and why, when they said.
    var told = banning == nil ? "You were disconnected" : "You were banned"
    if let admin {
      told += " by \(admin.name)"
    }
    if banning == .temporarilyBan {
      told += " for \(Self.banLengthText(length))"
    }
    told += banning != nil ? why.map { ": “\($0)”" } ?? "." : "."
    // A ban is for everyone from there, so whoever else they are there goes too.
    let leaving = banning == nil ? [target] : self.sessions.values.filter { other in
      other.connection.id == target.connection.id || !other.isHost && !other.connection.isLoopback && HotlineServerGate.group(of: other.connection.address) == banned
    }
    for session in leaving {
      var notice = self.newTransaction(.disconnectMessage)
      notice.setFieldText(type: .data, val: told, encoding: session.textEncoding)
      session.connection.send(notice)
    }
    let kind: HotlineServerActivity.Kind = switch banning {
    case nil: .disconnected
    case .temporarilyBan: .bannedForAWhile
    case .permanentlyBan: .bannedForGood
    }
    var entry = self.entry(kind, about: target, detail: banning == .temporarilyBan ? Self.banDetail(length) : nil)
    entry.visitor = visitor ?? target.visitor
    entry.actor = admin?.visitor ?? HotlineServerVisitor.host
    entry.actorName = admin?.name
    self.activity.note(entry)
    for session in leaving {
      await self.end(session.connection.id, closeAtOnce: false)
    }
  }

  /// Disconnects someone who's flooding, and everyone else from where they are, keeping it out for
  /// `temporaryBan`, as classic servers did. Not this Mac, which is never banned, nor where someone
  /// who can't be disconnected is too, who'd be shut out: then only they're disconnected.
  func removeForFlooding(_ id: Int) async {
    guard let target = self.sessions[id] else {
      return
    }
    let banned = HotlineServerGate.group(of: target.connection.address)
    let isShared = self.sessions.values.contains { other in
      other.connection.id != id && other.access.contains(.cantBeDisconnected) && HotlineServerGate.group(of: other.connection.address) == banned
    }
    let banning = !target.connection.isLoopback && !isShared
    if banning {
      let ends = Self.banEnds(after: Self.temporaryBan)
      self.banList.insert(banned, until: ends.until)
      self.noteBanForNow(HotlineServerBan(address: banned, name: target.name, login: target.login, expires: ends.date, isForFlooding: true))
      self.eventSink.yield(.bansChanged)
    }
    let leaving = !banning ? [target] : self.sessions.values.filter { other in
      other.connection.id == id || !other.isHost && !other.connection.isLoopback && HotlineServerGate.group(of: other.connection.address) == banned
    }
    let told = banning ? "\(Self.floodedMessage) You can connect again in \(Self.waitText(Self.temporaryBan))." : Self.floodedMessage
    for session in leaving {
      var notice = self.newTransaction(.disconnectMessage)
      notice.setFieldText(type: .data, val: told, encoding: session.textEncoding)
      session.connection.send(notice)
    }
    self.activity.note(self.entry(banning ? .bannedForNow : .disconnected, about: target, detail: HotlineServerActivity.Reason.flooding.rawValue))
    for session in leaving {
      await self.end(session.connection.id, closeAtOnce: false)
    }
  }

  static let floodedMessage = "You were disconnected for sending too much, too fast."

  /// Why someone from `address` can't come in, and, when it's only for a while, when they can: as
  /// they were flooding, or as they're banned for a while.
  func bannedMessage(for address: String) -> String {
    guard let ends = self.banList.ends(address) else {
      return "You're banned from this server."
    }
    let again = "You can connect again in \(Self.waitText(ends - .now))."
    // Kept out by the server, for flooding, which is always of where they are, as it is.
    let group = HotlineServerGate.group(of: address)
    let now = Date.now
    let flooded = self.bansForNow.contains { $0.isForFlooding && $0.address == group && ($0.expires ?? .distantPast) > now }
    return flooded ? "You were sending too much, too fast. \(again)" : "You're banned from this server. \(again)"
  }

  /// Lets an address in again, lifting every ban it's under: of it, its network, or a range it's
  /// in, as letting someone back in is what's asked. It's noted as `visitor`'s, if one's given.
  public func liftBan(address: String, visitor: HotlineServerVisitor.ID? = nil, name: String? = nil) async {
    let exactly: Set<String> = [address, HotlineServerGate.group(of: address)]
    func covers(_ ban: HotlineServerBan) -> Bool {
      exactly.contains(ban.address) || ban.range?.contains(address) == true
    }
    for ban in (try? await self.database.bans()) ?? [] where covers(ban) {
      try? await self.database.removeBan(id: ban.id)
    }
    self.bansForNow.removeAll(where: covers)
    await self.refreshBanList()
    self.eventSink.yield(.bansChanged)
    if let visitor {
      self.activity.note(HotlineServerActivity(kind: .unbanned, visitor: visitor, name: name, address: address, actor: HotlineServerVisitor.host))
      await self.writeActivity()
    }
  }

  // MARK: - Bans, as the Host Keeps Them

  /// Every ban, the newest first: those saved, for good or for a while, and those for now, until it
  /// stops, or after flooding, leaving out any whose time is up.
  public func bans() async -> [HotlineServerBan] {
    let now = Date.now
    let saved = (try? await self.database.bans()) ?? []
    return (saved + self.bansForNow)
      .filter { $0.expires.map { $0 > now } ?? true }
      .sorted { $0.created > $1.created }
  }

  /// Bans what the host typed, an address or a range of them, for `length`, as who `name` says, for
  /// `reason`, and disconnects anyone on from there, though never this Mac's own, telling them why.
  /// Throws why not, for what isn't an address, is too many of them, or takes in this Mac.
  public func ban(_ typed: String, name: String? = nil, reason: String? = nil, for length: HotlineServerBan.Length) async throws {
    let range = try HotlineServerBan.target(of: typed).get()
    let name = name.map { HotlineServerText.name($0) }.flatMap { $0.isEmpty ? nil : $0 }
    let reason = HotlineServerBan.reason(reason)
    let expires = length.duration.map { Date.now.addingTimeInterval($0) }
    let ban = HotlineServerBan(address: range.text, name: name, expires: expires, reason: reason, isForNow: length == .untilServerStops)
    if length == .untilServerStops {
      self.noteBanForNow(ban)
    } else {
      _ = try await self.database.add(ban)
    }
    await self.refreshBanList()
    self.eventSink.yield(.bansChanged)

    let kind: HotlineServerActivity.Kind = switch length {
    case .forGood: .bannedForGood
    case .untilServerStops: .bannedForNow
    case .hour, .day, .week: .bannedForAWhile
    }
    self.activity.note(HotlineServerActivity(
      kind: kind, name: name ?? range.text, address: range.text, detail: length.duration.map { String(Int($0)) }, actor: HotlineServerVisitor.host
    ))
    // Anyone on from there goes, as anyone banned does, told why, if there's a reason.
    let leaving = self.sessions.values.filter { !$0.isHost && !$0.connection.isLoopback && range.contains($0.connection.address) }
    let told = reason.map { "You were banned: “\($0)”" } ?? "You were banned."
    for session in leaving {
      var notice = self.newTransaction(.disconnectMessage)
      notice.setFieldText(type: .data, val: told, encoding: session.textEncoding)
      session.connection.send(notice)
      var entry = self.entry(.disconnected, about: session)
      entry.actor = HotlineServerVisitor.host
      self.activity.note(entry)
    }
    for session in leaving {
      await self.end(session.connection.id, closeAtOnce: false)
    }
    await self.writeActivity()
  }

  /// Lifts one ban, as the host chose it from them all, leaving any others as they are, though
  /// they may cover the same addresses.
  public func liftBan(_ ban: HotlineServerBan) async {
    if ban.isForNow {
      self.bansForNow.removeAll { $0.id == ban.id }
    } else {
      try? await self.database.removeBan(id: ban.id)
    }
    await self.refreshBanList()
    self.eventSink.yield(.bansChanged)
    self.activity.note(HotlineServerActivity(kind: .unbanned, name: ban.name ?? ban.address, address: ban.address, actor: HotlineServerVisitor.host))
    await self.writeActivity()
  }

  /// Keeps a ban for now, until the server stops, or `expires`, in place of any for now of the
  /// same addresses, forgetting any whose time is up, so a server that's on for months doesn't
  /// keep every one it ever made.
  func noteBanForNow(_ ban: HotlineServerBan) {
    var ban = ban
    self.lastBanForNowID -= 1
    ban.id = self.lastBanForNowID
    ban.isForNow = true
    let now = Date.now
    self.bansForNow.removeAll { $0.address == ban.address || $0.expires.map { $0 <= now } == true }
    self.bansForNow.append(ban)
  }

  /// Brings who's turned away up to date with every ban there is: those saved, and those for now.
  func refreshBanList() async {
    let now = Date.now
    var forGood: [String] = []
    var timed: [String: ContinuousClock.Instant] = [:]
    for ban in ((try? await self.database.bans()) ?? []) + self.bansForNow {
      guard let expires = ban.expires else {
        forGood.append(ban.address)
        continue
      }
      guard expires > now else {
        continue
      }
      let until = ContinuousClock.now + .seconds(expires.timeIntervalSince(now))
      timed[ban.address] = max(timed[ban.address] ?? until, until)
    }
    self.banList.replace(forGood: forGood, until: timed)
  }
}
#endif
