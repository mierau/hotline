#if os(macOS)
import Foundation

/// The message board: its posts, the newest first, as one piece of text, and each new one sent to
/// everyone who can read the board as it's posted, as classic servers do.
extension HotlineServer {
  /// What anyone who reads the board, or posts to it, is told while it's off.
  static let boardIsOff = "This server's message board is off."
  /// The most a post can be, in bytes, as 1.9 takes.
  public static let boardPostLimit = 8_192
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
    guard self.configuration.hasMessageBoard else {
      self.replyError(to: request, in: id, Self.boardIsOff)
      return
    }
    guard session.access.contains(.canReadMessageBoard) else {
      self.replyError(to: request, in: id, "You can't read the message board on this server.")
      return
    }
    // Made once for each way people read it, and kept until the board changes.
    let encoding = session.textEncoding
    let version = await self.database.boardVersion
    let key = SentKey(version: version, hidesWords: self.configuration.hidesOffensiveWords, timeZone: TimeZone.current.identifier)
    let board: Data
    if let sent = self.boardSent, sent.key == key, let bytes = sent.bytes[encoding] {
      board = bytes
    } else {
      let read = await self.readBoard(for: encoding, hidingWords: key.hidesWords)
      board = read.board
      if read.isWhole {
        var bytes = self.boardSent.flatMap { $0.key == key ? $0.bytes : nil } ?? [:]
        bytes[encoding] = read.board
        self.boardSent = (key, bytes)
      }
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

  /// The board as it's sent, its newest posts, as many whole ones as fit in one field, read a page
  /// at a time until no more fit, so a board of big posts isn't all read to send a few, and
  /// whether it was all read, as what couldn't be isn't kept.
  private func readBoard(for encoding: HotlineTextEncoding, hidingWords: Bool) async -> (board: Data, isWhole: Bool) {
    let limit = HotlineTransactionField.maximumDataSize
    var board = Data()
    var before: Int64?
    do {
      reading: while true {
        let page = try await self.database.boardPosts(limit: Self.boardPage, before: before, includingHidden: false)
        guard !page.isEmpty else {
          break
        }
        for post in page {
          let text = post.boardText(for: encoding, hidingWords: hidingWords)
          guard board.count + text.count <= limit else {
            break reading
          }
          board.append(text)
        }
        before = page.last?.id
      }
    } catch {
      return (board, false)
    }
    return (board, true)
  }

  /// 103: a post, which goes at the top of the board, and to everyone who can read it, the poster
  /// too, as their client shows it as it comes back. That's before anything else they've asked for
  /// is answered, as Hotline asks for the board straight after, and would show it twice otherwise.
  func postToBoard(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard self.configuration.hasMessageBoard else {
      self.replyError(to: request, in: id, Self.boardIsOff)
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
    let size = min(field?.data.count ?? 0, Self.boardPostLimit)
    guard self.takeText(size, from: id) else {
      self.replyError(to: request, in: id, Self.refusal(done: "posted", wait: self.textWait(size, from: id)))
      self.noteRefused(session)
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
    // Written once for each way people read it.
    var written: [HotlineTextEncoding: Data] = [:]
    for reader in self.activeSessions() where reader.access.contains(.canReadMessageBoard) {
      let text = written[reader.textEncoding] ?? post.boardText(for: reader.textEncoding, hidingWords: self.configuration.hidesOffensiveWords)
      written[reader.textEncoding] = text
      var notice = self.newTransaction(.newMessage)
      notice.setFieldData(type: .data, val: text)
      self.send(notice, to: reader)
    }
    self.activity.note(self.entry(.boardPost, about: session, detail: HotlineServerText.kept(said.text)))
  }

  // MARK: - For the App

  /// Posts to the board as the server's host, from the app, by `name`, or the server's own name
  /// if that's blank: tidied as anyone's post is, and no longer than one can be, but held to no
  /// posting pace. It goes at the top, and to everyone who can read the board, while it's on.
  /// It's given back as it's kept.
  @discardableResult
  public func postToBoard(_ text: String, as name: String) async throws -> HotlineServerBoardPost {
    let said = HotlineServerBoardPost.unforgeable(HotlineServerText.Said(HotlineServerText.text(text)))
    guard !said.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw BoardEditFailure.empty
    }
    guard said.text.utf8.count <= Self.boardPostLimit else {
      throw BoardEditFailure.tooLong
    }
    let given = HotlineServerText.name(name).trimmingCharacters(in: .whitespaces)
    let name = given.isEmpty ? self.configuration.name : given
    let post = try await self.database.addBoardPost(name: name, login: nil, address: nil, said: said)
    if self.configuration.hasMessageBoard {
      var written: [HotlineTextEncoding: Data] = [:]
      for reader in self.activeSessions() where reader.access.contains(.canReadMessageBoard) {
        let text = written[reader.textEncoding] ?? post.boardText(for: reader.textEncoding, hidingWords: self.configuration.hidesOffensiveWords)
        written[reader.textEncoding] = text
        var notice = self.newTransaction(.newMessage)
        notice.setFieldData(type: .data, val: text)
        self.send(notice, to: reader)
      }
    }
    self.activity.note(HotlineServerActivity(kind: .boardPost, visitor: HotlineServerVisitor.host, name: name.isEmpty ? nil : name, detail: HotlineServerText.kept(said.text)))
    return post
  }

  /// Takes a post off the board, as the server's host can, noting whose it was and what it said.
  /// Clients see it gone when they next read the board.
  public func deleteBoardPost(_ post: HotlineServerBoardPost) async throws {
    try await self.database.deleteBoardPost(id: post.id)
    self.activity.note(HotlineServerActivity(kind: .boardPostDeleted, detail: HotlineServerActivity.detail(post.name, post.said.text), actor: HotlineServerVisitor.host))
  }

  /// Changes what a post says, as the server's host can, as 1.9's hosts did in the board's file,
  /// keeping who posted it and when, and noting whose it was. It's tidied as anyone's post is, so
  /// it can't look like another post. Clients see the change when they next read the board. It's
  /// given back as it is now, or nil if it's no longer on the board.
  public func editBoardPost(_ post: HotlineServerBoardPost, text: String) async throws -> HotlineServerBoardPost? {
    let said = HotlineServerBoardPost.unforgeable(HotlineServerText.Said(HotlineServerText.text(text)))
    guard !said.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw BoardEditFailure.empty
    }
    guard said.text.utf8.count <= Self.boardPostLimit else {
      throw BoardEditFailure.tooLong
    }
    // Unchanged, it stays as it was, with the bytes a classic client wrote it in.
    guard said.text != post.said.text else {
      return post
    }
    guard let edited = try await self.database.updateBoardPost(id: post.id, said: said) else {
      return nil
    }
    // One entry for a post edited over and over, as it's saved as it's written, saying what it says
    // now.
    self.activity.count(.boardPostEdited, visitor: nil, key: "post \(post.id)", lull: .seconds(300)) { entry in
      entry.detail = HotlineServerActivity.detail(post.name, said.text)
      entry.actor = HotlineServerVisitor.host
    }
    return edited
  }

  /// Why a post couldn't be changed.
  public enum BoardEditFailure: LocalizedError, Equatable {
    /// There's nothing left in it. Deleting it is how it's taken off.
    case empty
    /// It's longer than `boardPostLimit`.
    case tooLong

    public var errorDescription: String? {
      switch self {
      case .empty: "A post needs something in it. To take it off the board, delete it."
      case .tooLong: "Posts can be up to \(HotlineServer.boardPostLimit.formatted()) bytes."
      }
    }
  }

  /// Hides a post from everyone, as the server's host can, keeping it, for them, and the activity,
  /// or shows it again, noting whose it is. Clients see it gone, or back, when they next read the
  /// board. It's given back as it is now, or nil if it's no longer on the board.
  public func hideBoardPost(_ post: HotlineServerBoardPost, _ hidden: Bool) async throws -> HotlineServerBoardPost? {
    guard post.isHidden != hidden else {
      return post
    }
    guard let changed = try await self.database.setBoardPostHidden(id: post.id, hidden) else {
      return nil
    }
    self.activity.note(HotlineServerActivity(kind: hidden ? .boardPostHidden : .boardPostShown, detail: HotlineServerActivity.detail(post.name, post.said.text), actor: HotlineServerVisitor.host))
    return changed
  }

  /// Takes every post `visitor` made off the board, as when they're banned for what they posted,
  /// noting each, and says how many there were.
  @discardableResult
  public func deleteBoardPosts(by visitor: HotlineServerVisitor.ID) async throws -> Int {
    let theirs = try await self.database.boardPosts().filter { $0.visitor == visitor }
    for post in theirs {
      try await self.deleteBoardPost(post)
    }
    return theirs.count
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
    // Neither's taken unless both can be, so a post that's turned away doesn't count against them.
    let hourly = Double(Self.postsPerHour) / 3_600
    let hourWait = posting.hourly.wait(for: 1, perSecond: hourly, now: now) ?? .zero
    let burstWait = posting.allowance.wait(for: 1, perSecond: Self.postsPerSecond, now: now) ?? .zero
    guard hourWait == .zero, burstWait == .zero else {
      self.posting[session.person] = posting
      let reason = hourWait > .zero
        ? Self.refusal(done: "posted", within: "in the last hour", wait: max(hourWait, burstWait))
        : Self.refusal(done: "posted", wait: burstWait)
      self.replyError(to: request, in: id, reason)
      self.noteRefused(session)
      return false
    }
    _ = posting.hourly.take(burst: Self.postsPerHour, perSecond: hourly, now: now)
    _ = posting.allowance.take(burst: Self.postBurst, perSecond: Self.postsPerSecond, now: now)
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
