#if os(macOS)
import Foundation

extension HotlineServer {
  // MARK: - Public Chat

  /// A line of chat, to everyone who reads chat, or to a private chat's members. It goes back to
  /// whoever said it too, since clients only show their own lines when the server sends them.
  func chat(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id], let field = request.getField(type: .data) else {
      return
    }
    let emote = request.getField(type: .chatOptions)?.getInteger() == 1
    let chatID = request.getField(type: .chatID)?.getInteger().flatMap { UInt32(exactly: $0) } ?? 0

    // In a private chat or not, chatting takes being allowed to.
    guard session.access.contains(.canSendChat) else {
      self.refuse(request, from: session, "Your message wasn't sent, because you can't chat on this server.")
      return
    }
    let recipients: [Session]
    if chatID != 0 {
      guard let chat = self.chats[chatID], chat.members.contains(session.userID) else {
        self.refuse(request, from: session, "Your message wasn't sent, because you're not in that chat anymore.")
        return
      }
      recipients = chat.members.compactMap(self.session(forUser:))
    } else {
      recipients = self.activeSessions().filter { $0.access.contains(.canReadChat) || $0.connection.id == id }
    }
    // Paid for by what was sent, before any work's done with it, and no more of it read than
    // can be said.
    let limit = self.configuration.limits.maxChatSize
    let sent = min(field.data.count, limit)
    guard self.takeText(sent, from: id) else {
      self.slowDown(request, from: session, wait: self.textWait(sent, from: id))
      return
    }
    guard let text = self.said(field, limit: limit, from: id) else {
      return
    }
    let said = HotlineServerText.chatLine(from: session.spokenName, saying: self.hidingWords(text), emote: emote, limit: limit)
    guard !said.isEmpty else {
      return
    }
    // Then for the rest of it, as it reaches people: their name at the start of every line can
    // make a little said a lot to read.
    guard self.takeText(said.text.utf8.count, paid: sent, from: id) else {
      self.slowDown(request, from: session, wait: self.textWait(said.text.utf8.count, paid: sent, from: id))
      return
    }

    // Written once for each way people read it.
    var written: [HotlineTextEncoding: Data] = [:]
    for recipient in recipients {
      let bytes = written[recipient.textEncoding] ?? Data(said.bytes(for: recipient.textEncoding))
      written[recipient.textEncoding] = bytes
      var line = self.newTransaction(.chatMessage)
      line.setFieldData(type: .data, val: bytes)
      if chatID != 0 {
        line.setFieldUInt32(type: .chatID, val: chatID)
      }
      self.send(line, to: recipient)
    }
    // Counted, but not kept, unless it's the chat everyone's in while it's recorded, which they
    // were told as they came in. Private chats never are.
    if chatID == 0 {
      self.statistics.count(\.chatMessages)
    }
    if chatID == 0, self.configuration.recordsChat {
      self.activity.note(self.entry(emote ? .emote : .chat, about: session, detail: HotlineServerText.kept(text.text)))
    }
  }

  /// Tells someone their message wasn't sent, as they've said more than the server allows, and
  /// when they can try again, and counts it.
  private func slowDown(_ request: HotlineTransaction, from session: Session, wait: Duration?) {
    self.refuse(request, from: session, Self.refusal("Your message wasn't sent", wait: wait))
    self.noteRefused(session)
  }

  /// Tells someone their chat wasn't sent, and why, twice over. A server message says so, though
  /// no more than every ten seconds, as that's all classic clients show, since they never wait for
  /// chat to be answered, and quietly drop an answer that comes. An error answers it too, every
  /// time, for Hotline to put their words back where they type, as it does for Mobius's.
  private func refuse(_ request: HotlineTransaction, from session: Session, _ reason: String) {
    self.tellSparingly(session.connection.id, reason)
    self.replyError(to: request, in: session.connection.id, reason)
  }

  // MARK: - Private Chat

  /// Starts a private chat, with whoever started it in it, and invites the people named.
  func inviteToNewChat(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id] else {
      return
    }
    guard session.access.contains(.canCreateChat) else {
      self.replyError(to: request, in: id, "You can't start private chats on this server.")
      return
    }
    guard self.chats.values.count(where: { $0.members.contains(session.userID) }) < self.configuration.limits.maxPrivateChats else {
      self.replyError(to: request, in: id, "You're in as many private chats as this server allows.")
      return
    }
    var chatID: UInt32
    repeat {
      chatID = UInt32.random(in: 1...UInt32.max)
    } while self.chats[chatID] != nil

    self.chats[chatID] = PrivateChat(members: [session.userID])
    // Only so many at once, however many are named.
    var invited = Set<UInt16>()
    for field in request.fields where field.type == .userID {
      guard invited.count < Self.maxInvitationsAtOnce else {
        break
      }
      if let userID = field.getUInt16(), userID != session.userID, invited.insert(userID).inserted {
        self.invite(userID, to: chatID, from: id)
      }
    }
    self.reply(to: request, in: id) { reply, encoding in
      reply.setFieldUInt32(type: .chatID, val: chatID)
      reply.setFieldUInt16(type: .userID, val: session.userID)
      reply.setFieldUInt16(type: .userIconID, val: session.iconID)
      reply.setFieldUInt16(type: .userFlags, val: session.flags)
      reply.setFieldData(type: .userName, val: Data(session.spokenName.bytes(for: encoding)))
    }
  }

  /// The most people one request can invite into a chat.
  static let maxInvitationsAtOnce = 32

  /// Invites someone more into a private chat they're in.
  func inviteToChat(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id],
          let userID = request.getField(type: .userID)?.getUInt16(),
          let chatID = request.getField(type: .chatID)?.getInteger().flatMap({ UInt32(exactly: $0) }),
          self.chats[chatID]?.members.contains(session.userID) == true else {
      return
    }
    self.invite(userID, to: chatID, from: id)
  }

  /// Asks someone to join a chat, unless they're already in it or asked, or they don't take
  /// invitations.
  private func invite(_ userID: UInt16, to chatID: UInt32, from id: Int) {
    guard let inviter = self.sessions[id],
          let invitee = self.session(forUser: userID),
          let chat = self.chats[chatID],
          !chat.members.contains(userID), !chat.invited.contains(userID) else {
      return
    }
    guard !invitee.options.contains(.refusePrivateChat) else {
      self.tellSparingly(id, "\(invitee.shownName) doesn't take private chat invitations.")
      return
    }
    guard self.takeText(from: id) else {
      self.tellSparingly(id, Self.refusal("Your invitation wasn't sent", wait: self.textWait(0, from: id)))
      self.noteRefused(inviter)
      return
    }
    self.chats[chatID]?.invited.insert(userID)

    var invitation = self.newTransaction(.inviteToChat)
    invitation.setFieldUInt32(type: .chatID, val: chatID)
    invitation.setFieldUInt16(type: .userID, val: inviter.userID)
    invitation.setFieldData(type: .userName, val: Data(inviter.spokenName.bytes(for: invitee.textEncoding)))
    if let subject = self.chats[chatID]?.subject, !subject.isEmpty {
      invitation.setFieldData(type: .chatSubject, val: Data(self.hidingWords(subject).bytes(for: invitee.textEncoding)))
    }
    self.send(invitation, to: invitee)
    // How many, never to whom.
    self.activity.count(.invitations, visitor: inviter.visitor, lull: Self.messagesLull) { entry in
      entry.name = inviter.name
      entry.address = inviter.connection.address
      entry.login = inviter.login
    }
  }

  func rejectChatInvite(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id],
          let chatID = request.getField(type: .chatID)?.getInteger().flatMap({ UInt32(exactly: $0) }) else {
      return
    }
    self.chats[chatID]?.invited.remove(session.userID)
  }

  /// Joins a chat someone was invited to: they're told who's in it and what it's about, and
  /// everyone in it that they've arrived.
  func joinChat(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id],
          let chatID = request.getField(type: .chatID)?.getInteger().flatMap({ UInt32(exactly: $0) }),
          var chat = self.chats[chatID],
          chat.invited.contains(session.userID) || chat.members.contains(session.userID) else {
      self.replyError(to: request, in: id, "That chat isn't there to join anymore.")
      return
    }
    chat.invited.remove(session.userID)
    if !chat.members.contains(session.userID) {
      guard self.chats.values.count(where: { $0.members.contains(session.userID) }) < self.configuration.limits.maxPrivateChats else {
        self.replyError(to: request, in: id, "You're in as many private chats as this server allows.")
        return
      }
      for member in chat.members.compactMap(self.session(forUser:)) {
        var joined = self.newTransaction(.notifyChatOfUserChange)
        joined.setFieldUInt32(type: .chatID, val: chatID)
        joined.setFieldUInt16(type: .userID, val: session.userID)
        joined.setFieldUInt16(type: .userIconID, val: session.iconID)
        joined.setFieldUInt16(type: .userFlags, val: session.flags)
        joined.setFieldData(type: .userName, val: Data(session.spokenName.bytes(for: member.textEncoding)))
        self.send(joined, to: member)
      }
      chat.members.append(session.userID)
    }
    self.chats[chatID] = chat

    let members = chat.members.compactMap(self.session(forUser:))
    let subject = self.hidingWords(chat.subject)
    self.reply(to: request, in: id) { reply, encoding in
      reply.setFieldData(type: .chatSubject, val: Data(subject.bytes(for: encoding)))
      for member in members {
        reply.setFieldData(type: .userNameWithInfo, val: member.record(for: encoding))
      }
    }
  }

  func leaveChat(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id],
          let chatID = request.getField(type: .chatID)?.getInteger().flatMap({ UInt32(exactly: $0) }) else {
      return
    }
    self.leave(chatID, userID: session.userID, notify: true)
  }

  func setChatSubject(_ request: HotlineTransaction, from id: Int) {
    guard let session = self.sessions[id],
          let chatID = request.getField(type: .chatID)?.getInteger().flatMap({ UInt32(exactly: $0) }),
          let chat = self.chats[chatID], chat.members.contains(session.userID) else {
      return
    }
    let limit = HotlineServerText.subjectLimit
    let subject = HotlineServerText.name(self.said(request.getField(type: .chatSubject), limit: limit.bytes * 4, from: id) ?? HotlineServerText.Said(""), limit: limit)
    guard subject != chat.subject else {
      return
    }
    guard self.takeText(subject.text.utf8.count, from: id) else {
      self.tellSparingly(id, Self.refusal("The subject wasn't changed", wait: self.textWait(subject.text.utf8.count, from: id)))
      self.noteRefused(session)
      return
    }
    self.chats[chatID]?.subject = subject
    for member in chat.members.compactMap(self.session(forUser:)) {
      var notice = self.newTransaction(.notifyChatSubject)
      notice.setFieldUInt32(type: .chatID, val: chatID)
      notice.setFieldData(type: .chatSubject, val: Data(self.hidingWords(subject).bytes(for: member.textEncoding)))
      self.send(notice, to: member)
    }
  }

  /// Takes someone out of every chat they're in or invited to, as when they disconnect.
  func leaveChats(_ userID: UInt16, notify: Bool) {
    for chatID in Array(self.chats.keys) {
      self.chats[chatID]?.invited.remove(userID)
      self.leave(chatID, userID: userID, notify: notify)
    }
  }

  private func leave(_ chatID: UInt32, userID: UInt16, notify: Bool) {
    guard var chat = self.chats[chatID], let index = chat.members.firstIndex(of: userID) else {
      return
    }
    chat.members.remove(at: index)
    guard !chat.members.isEmpty else {
      self.chats[chatID] = nil
      return
    }
    self.chats[chatID] = chat
    guard notify else {
      return
    }
    for member in chat.members.compactMap(self.session(forUser:)) {
      var left = self.newTransaction(.notifyChatOfUserDelete)
      left.setFieldUInt32(type: .chatID, val: chatID)
      left.setFieldUInt16(type: .userID, val: userID)
      self.send(left, to: member)
    }
  }
}
#endif
