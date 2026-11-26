#if os(macOS)
import Foundation

/// The message board: its posts, the newest first, as one piece of text, and each new one sent to
/// everyone who can read the board as it's posted, as classic servers do.
extension HotlineServer {
  /// The most a post can be, in bytes, as 1.9 takes.
  static let boardPostLimit = 8_192
  /// How many posts, or articles, someone can make one after another, and then how many a second.
  static let postBurst = 3
  static let postsPerSecond = 0.1
  /// How long the same post isn't taken again from the same person.
  static let repeatedPostWindow: Duration = .seconds(60)
  /// How many posts are read at a time for the board, until no more fit in what's sent.
  static let boardPage = 25
  /// How many posts, or articles, one person can make in an hour, however they connect.
  static let postsPerHour = 30

  /// 101: the board, its newest posts, as many whole ones as fit in one field.
  func messageBoard(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard session.access.contains(.canReadMessageBoard) else {
      self.replyError(to: request, in: id, "You can't read the message board on this server.")
      return
    }
    // A page at a time, until no more fit, so a board of big posts isn't all read to send a few.
    let encoding = session.textEncoding
    let hidesWords = self.configuration.hidesOffensiveWords
    let limit = HotlineTransactionField.maximumDataSize
    var board = Data()
    var before: Int64?
    reading: while let page = try? await self.database.boardPosts(limit: Self.boardPage, before: before), !page.isEmpty {
      for post in page {
        let text = post.boardText(for: encoding, hidingWords: hidesWords)
        guard board.count + text.count <= limit else {
          break reading
        }
        board.append(text)
      }
      before = page.last?.id
    }
    guard self.sessions[id] != nil else {
      return
    }
    // An empty board is no field at all, as 1.9 sends it.
    self.reply(to: request, in: id) { reply, _ in
      if !board.isEmpty {
        reply.setFieldData(type: .data, val: board)
      }
    }
  }

  /// 103: a post, which goes at the top of the board, and to everyone who can read it, the poster
  /// too, as their client shows it as it comes back. That's before anything else they've asked for
  /// is answered, as Hotline asks for the board straight after, and would show it twice otherwise.
  func postToBoard(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard session.access.contains(.canPostMessageBoard) else {
      self.replyError(to: request, in: id, "You can't post to the message board on this server.")
      return
    }
    let field = request.getField(type: .data)
    guard (field?.data.count ?? 0) <= Self.boardPostLimit else {
      self.replyError(to: request, in: id, "That post is too long for this server. Posts can be up to \(Self.boardPostLimit.formatted()) bytes.")
      return
    }
    guard let said = self.said(field, limit: Self.boardPostLimit, from: id).map({ HotlineServerBoardPost.unforgeable(HotlineServerText.text($0, limit: Self.boardPostLimit)) }),
          !said.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      self.replyError(to: request, in: id, "There's nothing in that post.")
      return
    }
    // Paid for as anything said to everyone is, as it goes to everyone who reads the board.
    guard self.takeText(min(field?.data.count ?? 0, Self.boardPostLimit), from: id) else {
      self.replyError(to: request, in: id, "Slow down: you're posting faster than this server allows.")
      self.noteSlowedDown(session)
      return
    }
    guard self.takePost(said.text, from: id, request: request) else {
      return
    }
    let post: HotlineServerBoardPost
    do {
      post = try await self.database.addBoardPost(name: session.name, login: session.login, address: session.connection.address, said: said)
    } catch {
      self.replyError(to: request, in: id, "That post couldn't be saved.")
      return
    }
    self.reply(to: request, in: id)
    for reader in self.activeSessions() where reader.access.contains(.canReadMessageBoard) {
      var notice = self.newTransaction(.newMessage)
      notice.setFieldData(type: .data, val: post.boardText(for: reader.textEncoding, hidingWords: self.configuration.hidesOffensiveWords))
      self.send(notice, to: reader)
    }
    self.activity.note(self.entry(.boardPost, about: session, detail: HotlineServerText.kept(said.text)))
  }

  // MARK: - For the App

  /// Takes a post off the board, as the server's host can, noting whose it was and what it said.
  /// Clients see it gone when they next read the board.
  public func deleteBoardPost(_ post: HotlineServerBoardPost) async throws {
    try await self.database.deleteBoardPost(id: post.id)
    self.activity.note(HotlineServerActivity(kind: .boardPostDeleted, detail: HotlineServerActivity.detail(post.name, post.said.text), actor: HotlineServerVisitor.host))
  }

  /// Takes every post off the board, as the server's host can, noting how many there were.
  public func clearBoard() async throws {
    let count = try await self.database.countBoardPosts()
    try await self.database.clearBoard()
    if count > 0 {
      self.activity.note(HotlineServerActivity(kind: .boardCleared, count: count, actor: HotlineServerVisitor.host))
    }
  }

  /// Whether someone can post `text` now, to the board or the news: not what they just posted,
  /// and no faster than `postBurst` and `postsPerSecond` allow, nor more than `postsPerHour`,
  /// saying why not when they can't. It's counted for the person, not the connection, so
  /// connecting again starts nothing over. This Mac's host isn't held to it.
  func takePost(_ text: String, from id: Int, request: HotlineTransaction) -> Bool {
    guard let session = self.sessions[id] else {
      return false
    }
    guard !session.isHost else {
      return true
    }
    let now = ContinuousClock.now
    var posting = self.posting[session.person] ?? Posting(now: now)
    if let last = posting.last, last.text == text, now - last.at < Self.repeatedPostWindow {
      self.replyError(to: request, in: id, "You just posted that.")
      return false
    }
    guard posting.hourly.take(burst: Self.postsPerHour, perSecond: Double(Self.postsPerHour) / 3_600, now: now),
          posting.allowance.take(burst: Self.postBurst, perSecond: Self.postsPerSecond, now: now) else {
      self.posting[session.person] = posting
      self.replyError(to: request, in: id, "Slow down: you're posting faster than this server allows.")
      self.noteSlowedDown(session)
      return false
    }
    posting.last = (text, now)
    posting.used = now
    self.posting[session.person] = posting
    self.forgetOldPosting(now: now)
    return true
  }

  /// What one person has posted lately, for `takePost`.
  struct Posting: Sendable {
    var allowance: HotlineServerAllowance
    var hourly: HotlineServerAllowance
    var last: (text: String, at: ContinuousClock.Instant)?
    var used: ContinuousClock.Instant

    init(now: ContinuousClock.Instant) {
      self.allowance = HotlineServerAllowance(burst: HotlineServer.postBurst, now: now)
      self.hourly = HotlineServerAllowance(burst: HotlineServer.postsPerHour, now: now)
      self.used = now
    }
  }

  /// Lets go of what people posted over an hour ago, once many are kept, as their allowances
  /// have filled again by then.
  private func forgetOldPosting(now: ContinuousClock.Instant) {
    guard self.posting.count > 1_000 else {
      return
    }
    self.posting = self.posting.filter { now - $0.value.used < .seconds(3_600) }
  }
}
#endif
