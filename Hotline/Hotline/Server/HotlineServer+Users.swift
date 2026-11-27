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

  /// Disconnects someone, and bans them, for now or for good, if that's asked.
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
    await self.remove(target, by: session, banning: banning)
  }

  /// Disconnects someone the server's host chose, banning them if they asked.
  public func ban(personID: UInt16, permanently: Bool) async {
    guard let target = self.session(forUser: personID) else {
      return
    }
    await self.remove(target, by: nil, banning: permanently ? .permanentlyBan : .temporarilyBan)
    await self.writeActivity()
  }

  /// Bans whoever's come from `address`, for good or until the server stops, as the host chose,
  /// whether or not they're on, as `visitor`, which is who it's noted as being about. Anyone on
  /// from there is disconnected. This Mac is never banned.
  public func ban(visitor: HotlineServerVisitor.ID, address: String, name: String?, permanently: Bool) async {
    guard !HotlineServerGate.isLoopback(address) else {
      return
    }
    let banned = HotlineServerGate.group(of: address)
    if let on = self.sessions.values.first(where: { $0.stage == .active && !$0.isHost && HotlineServerGate.group(of: $0.connection.address) == banned }) {
      await self.remove(on, by: nil, banning: permanently ? .permanentlyBan : .temporarilyBan, as: visitor)
    } else {
      self.banList.insert(banned)
      if permanently {
        _ = try? await self.database.add(HotlineServerBan(address: banned, name: name))
      }
      self.activity.note(HotlineServerActivity(
        kind: permanently ? .bannedForGood : .bannedForNow, visitor: visitor, name: name,
        address: address, actor: HotlineServerVisitor.host
      ))
    }
    await self.writeActivity()
  }

  /// Whether connections from `address` are turned away, as it, or its network, is banned.
  public nonisolated func isBanned(_ address: String) -> Bool {
    self.banList.contains(address)
  }

  /// Disconnects someone, banning where they're from, if that's asked.
  ///
  /// - Parameters:
  ///   - admin: Who did it, or nil for the host, in the app.
  ///   - visitor: Who it's noted as being about, when it isn't who they are now.
  private func remove(_ target: Session, by admin: Session?, banning asked: HotlineUserDisconnectOptions?, as visitor: HotlineServerVisitor.ID? = nil) async {
    let address = target.connection.address
    // This Mac is never banned, which would shut out its own Hotline, and anyone it passes
    // connections along from. They're only disconnected.
    let banning = target.connection.isLoopback ? nil : asked
    // An IPv6 address is banned by its network, which one machine usually has the whole of.
    let banned = HotlineServerGate.group(of: address)
    switch banning {
    case .temporarilyBan:
      // Until the server stops, as classic servers have it.
      self.banList.insert(banned)
    case .permanentlyBan:
      self.banList.insert(banned)
      _ = try? await self.database.add(HotlineServerBan(address: banned, name: target.name, login: target.login))
    case nil:
      break
    }

    let reason = banning == nil ? "You were disconnected" : "You were banned"
    // A ban is for everyone from there, so whoever else they are there goes too.
    let leaving = banning == nil ? [target] : self.sessions.values.filter { other in
      other.connection.id == target.connection.id || !other.isHost && !other.connection.isLoopback && HotlineServerGate.group(of: other.connection.address) == banned
    }
    for session in leaving {
      var notice = self.newTransaction(.disconnectMessage)
      notice.setFieldText(type: .data, val: admin.map { "\(reason) by \($0.name)." } ?? "\(reason).", encoding: session.textEncoding)
      session.connection.send(notice)
    }
    var entry = self.entry(banning == nil ? .disconnected : banning == .permanentlyBan ? .bannedForGood : .bannedForNow, about: target)
    entry.visitor = visitor ?? target.visitor
    entry.actor = admin?.visitor ?? HotlineServerVisitor.host
    entry.actorName = admin?.name
    self.activity.note(entry)
    for session in leaving {
      await self.end(session.connection.id, closeAtOnce: false)
    }
  }

  /// Disconnects someone who's flooding, and everyone else from where they are, keeping it out for
  /// `floodBan`, as classic servers did. Not this Mac, which is never banned, nor where someone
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
      self.banList.insert(banned, until: .now + Self.floodBan)
    }
    let leaving = !banning ? [target] : self.sessions.values.filter { other in
      other.connection.id == id || !other.isHost && !other.connection.isLoopback && HotlineServerGate.group(of: other.connection.address) == banned
    }
    let told = banning ? "\(Self.floodedMessage) You can connect again in \(Self.waitText(Self.floodBan))." : Self.floodedMessage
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

  /// Why someone from `address` can't come in: they're banned, or kept out for a while for
  /// flooding, until they can come back.
  func bannedMessage(for address: String) -> String {
    guard let ends = self.banList.ends(address) else {
      return "You're banned from this server."
    }
    return "You were sending too much, too fast. You can connect again in \(Self.waitText(ends - .now))."
  }

  /// Lets an address in again, itself and its network, noting it as `visitor`'s, if one's given.
  public func liftBan(address: String, visitor: HotlineServerVisitor.ID? = nil, name: String? = nil) async {
    let lifted: Set<String> = [address, HotlineServerGate.group(of: address)]
    for banned in lifted {
      self.banList.remove(banned)
    }
    for ban in (try? await self.database.bans()) ?? [] where lifted.contains(ban.address) {
      try? await self.database.removeBan(id: ban.id)
    }
    if let visitor {
      self.activity.note(HotlineServerActivity(kind: .unbanned, visitor: visitor, name: name, address: address, actor: HotlineServerVisitor.host))
      await self.writeActivity()
    }
  }
}
#endif
