#if os(macOS)
import Foundation

/// News: bundles of bundles and categories, and categories of articles, threaded, which people
/// read, post and reply to, and those whose accounts allow it make and delete, as 1.9 has them.
/// Hotline shows bundles as categories, and categories as topics.
extension HotlineServer {
  /// The most a name in the news can be, in characters.
  static let newsNameLimit = 64
  /// How deep bundles go, counting the category at the bottom, how many things one bundle holds,
  /// and how many there are in all.
  static let newsDepthLimit = 8
  static let newsItemsPerBundle = 500
  static let newsItemsLimit = 2_000
  /// The most articles a category holds, and the most one says, in bytes.
  static let newsArticlesPerCategory = 5_000
  static let newsArticleLimit = HotlineTransactionField.maximumDataSize
  /// What anyone who asks for anything in the news but its top is told while it's off.
  static let newsIsOff = "This server's news is off."

  // MARK: - Reading

  /// 370: what's in a bundle, or at the top: a 323 field for each. Without access to read news,
  /// or while it's off, it's empty, rather than refused, as Hotline waits for good on a refusal.
  func listNews(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard self.configuration.hasNews, session.access.contains(.canReadMessageBoard) else {
      self.reply(to: request, in: id)
      return
    }
    let parent: Int64
    switch await self.newsTarget(request.getField(type: .newsPath), from: id) {
    case .top:
      parent = 0
    case .item(let item, _) where item.kind == .bundle:
      parent = item.id
    default:
      self.replyError(to: request, in: id, "Cannot get news list because the specified folder could not be found.")
      return
    }
    let items = (try? await self.database.newsItems(in: parent)) ?? []
    guard let session = self.sessions[id] else {
      return
    }
    self.reply(to: request, in: id) { reply, _ in
      for item in items {
        reply.setFieldData(type: .newsCategoryListData15, val: HotlineServerNewsWire.entry(for: item, in: session.textEncoding))
      }
    }
  }

  /// 371: a category's articles, as one 321 field.
  func listArticles(_ request: HotlineTransaction, from id: Int) async {
    guard self.newsIsOn(request, from: id) else {
      return
    }
    guard self.canReadNews(request, from: id) else {
      return
    }
    guard case .item(let category, _) = await self.newsTarget(request.getField(type: .newsPath), from: id), category.kind == .category else {
      self.replyError(to: request, in: id, "Cannot get article list because the specified category could not be found.")
      return
    }
    let articles = ((try? await self.database.newsArticles(in: category.id)) ?? []).map { self.hidingWords($0) }
    guard let session = self.sessions[id] else {
      return
    }
    self.reply(to: request, in: id) { reply, _ in
      reply.setFieldData(type: .newsArticleListData, val: HotlineServerNewsWire.list(of: articles, in: session.textEncoding))
    }
  }

  /// 400: an article: what it says, as plain text, its title, poster and date, and where it is
  /// among the rest.
  func readArticle(_ request: HotlineTransaction, from id: Int) async {
    guard self.newsIsOn(request, from: id) else {
      return
    }
    guard self.canReadNews(request, from: id) else {
      return
    }
    guard case .item(let category, _) = await self.newsTarget(request.getField(type: .newsPath), from: id), category.kind == .category else {
      self.replyError(to: request, in: id, "Cannot get article data because the specified category could not be found.")
      return
    }
    let number = Int64(request.getField(type: .newsArticleID)?.getInteger() ?? 0)
    let flavor = request.getField(type: .newsArticleDataFlavor).map { String(decoding: $0.data, as: UTF8.self) } ?? HotlineServerNewsWire.flavor
    guard flavor == HotlineServerNewsWire.flavor,
          let article = (try? await self.database.newsArticle(in: category.id, number: number)).map({ self.hidingWords($0) }),
          let body = article.body else {
      self.replyError(to: request, in: id, "Cannot get article data because an invalid category was specified.")
      return
    }
    let found = try? await self.database.newsLinks(in: category.id, number: number, parent: article.parent)
    guard let session = self.sessions[id] else {
      return
    }
    let links = (previous: found?.previous ?? 0, next: found?.next ?? 0, parent: article.parent, firstReply: found?.firstReply ?? 0)
    let encoding = session.textEncoding
    // Carriage returns for classic clients, as kept, and newlines for the rest, as they write them.
    let text = encoding.isClassic ? body.text : body.text.replacingOccurrences(of: "\r", with: "\n")
    self.reply(to: request, in: id) { reply, _ in
      reply.setFieldData(type: .newsArticleData, val: Data(HotlineServerText.Said(text: text, original: body.original, in: body.originalEncoding).bytes(for: encoding)))
      reply.setFieldUInt32(type: .newsArticlePrevious, val: UInt32(clamping: links.previous))
      reply.setFieldUInt32(type: .newsArticleNext, val: UInt32(clamping: links.next))
      reply.setFieldUInt32(type: .newsArticleParentArticle, val: UInt32(clamping: links.parent))
      reply.setFieldUInt32(type: .newsArticleFirstChildArticle, val: UInt32(clamping: links.firstReply))
      reply.setFieldData(type: .newsArticleTitle, val: Data(article.title.bytes(for: encoding, limit: HotlineServerNewsWire.stringLimit)))
      reply.setFieldData(type: .newsArticlePoster, val: Data(encoding.bytes(article.poster, limit: HotlineServerNewsWire.stringLimit)))
      reply.setFieldData(type: .newsArticleDataFlavor, val: Data(HotlineServerNewsWire.flavor.utf8))
      reply.setFieldData(type: .newsArticleDate, val: HotlineServerNewsWire.date(article.posted))
    }
  }

  // MARK: - Posting

  /// 410: an article, in a category, replying to another, or starting a thread of its own.
  func postArticle(_ request: HotlineTransaction, from id: Int) async {
    guard self.newsIsOn(request, from: id) else {
      return
    }
    guard let session = self.sessions[id] else {
      return
    }
    guard session.access.contains(.canPostMessageBoard) else {
      self.replyError(to: request, in: id, "You can't post news on this server.")
      return
    }
    guard case .item(let category, let names) = await self.newsTarget(request.getField(type: .newsPath), from: id), category.kind == .category else {
      self.replyError(to: request, in: id, "Cannot post article because the specified category could not be found.")
      return
    }
    // As they can now, after finding it.
    guard self.sessions[id]?.access.contains(.canPostMessageBoard) == true else {
      self.replyError(to: request, in: id, "You can't post news on this server.")
      return
    }
    let bodyField = request.getField(type: .newsArticleData)
    guard (bodyField?.data.count ?? 0) <= Self.newsArticleLimit else {
      self.replyError(to: request, in: id, "That article is too long for this server.")
      return
    }
    guard let body = self.said(bodyField, limit: Self.newsArticleLimit, from: id).map({ HotlineServerText.text($0, limit: Self.newsArticleLimit) }),
          !body.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      self.replyError(to: request, in: id, "Cannot post article because invalid data was specified.")
      return
    }
    let title = HotlineServerText.fitting(
      HotlineServerText.name(self.said(request.getField(type: .newsArticleTitle), limit: 1_024, from: id) ?? HotlineServerText.Said(""), limit: (characters: 255, bytes: 1_024)),
      characters: 255, bytes: HotlineServerNewsWire.stringLimit
    )
    guard self.takePost(title.text + "\r" + body.text, from: id, request: request), let session = self.sessions[id] else {
      return
    }
    let parent = Int64(request.getField(type: .newsArticleID)?.getInteger() ?? 0)
    let flags = Int64(request.getField(type: .newsArticleFlags)?.getInteger() ?? 0)
    do {
      _ = try await self.database.postNewsArticle(
        in: category.id, replyingTo: parent, title: title, poster: session.name, login: session.login,
        address: session.connection.address, flags: flags, body: body
      )
    } catch HotlineServerDatabase.Failure.newsFull {
      self.replyError(to: request, in: id, "That topic has as many articles as this server keeps. Ask an admin to make room.")
      return
    } catch {
      self.replyError(to: request, in: id, "Cannot post article because the specified category could not be found.")
      return
    }
    self.reply(to: request, in: id)
    self.activity.note(self.entry(.articlePosted, about: session, detail: HotlineServerActivity.detail(names.joined(separator: "/"), title.text)))
  }

  /// 411: an article, with its replies, or without, as asked.
  func deleteArticle(_ request: HotlineTransaction, from id: Int) async {
    guard self.newsIsOn(request, from: id) else {
      return
    }
    guard let session = self.sessions[id] else {
      return
    }
    guard session.access.contains(.canDeleteNewsArticles) else {
      self.replyError(to: request, in: id, "You can't delete news articles on this server.")
      return
    }
    guard case .item(let category, let names) = await self.newsTarget(request.getField(type: .newsPath), from: id), category.kind == .category else {
      self.replyError(to: request, in: id, "Cannot delete article because the specified category could not be found.")
      return
    }
    guard self.sessions[id]?.access.contains(.canDeleteNewsArticles) == true else {
      self.replyError(to: request, in: id, "You can't delete news articles on this server.")
      return
    }
    let number = Int64(request.getField(type: .newsArticleID)?.getInteger() ?? 0)
    let withReplies = (request.getField(type: .newsArticleRecursiveDelete)?.getInteger() ?? 0) != 0
    let title = (try? await self.database.newsArticle(in: category.id, number: number))?.title.text
    guard let title, (try? await self.database.deleteNewsArticle(in: category.id, number: number, withReplies: withReplies)) == true else {
      self.replyError(to: request, in: id, "Cannot delete article because an invalid category or item was specified.")
      return
    }
    self.reply(to: request, in: id)
    if let session = self.sessions[id] {
      self.activity.note(self.entry(.articleDeleted, about: session, detail: HotlineServerActivity.detail(names.joined(separator: "/"), title, withReplies ? "replies" : "")))
    }
  }

  // MARK: - Bundles and Categories

  /// 381: a bundle, named in 201, in another, or at the top. 382: a category, named in 322.
  func makeNewsItem(_ kind: HotlineServerNewsItem.Kind, _ request: HotlineTransaction, from id: Int) async {
    guard self.newsIsOn(request, from: id) else {
      return
    }
    guard let session = self.sessions[id] else {
      return
    }
    let what = kind == .bundle ? "news bundle" : "news category"
    guard session.access.contains(kind == .bundle ? .canCreateNewsFolders : .canCreateNewsCategories) else {
      self.replyError(to: request, in: id, kind == .bundle ? "You can't make news categories on this server." : "You can't make news topics on this server.")
      return
    }
    let field = request.getField(type: kind == .bundle ? .fileName : .newsCategoryName)
    let name: String
    switch Self.newsName(self.said(field, limit: 1_024, from: id)?.text ?? "") {
    case .success(let named):
      name = named
    case .failure(.unusableName(let named)):
      self.replyError(to: request, in: id, "Cannot create \(what) “\(named)” because its name is too long or has characters that can't be used.")
      return
    case .failure:
      self.replyError(to: request, in: id, "Cannot create \(what) because it has no name.")
      return
    }
    let path = HotlineServerShare.Path(field: request.getField(type: .newsPath))
    let parent: Int64
    let parentNames: [String]
    switch await self.newsTarget(request.getField(type: .newsPath), from: id) {
    case .top:
      (parent, parentNames) = (0, [])
    case .item(let item, let names) where item.kind == .bundle:
      (parent, parentNames) = (item.id, names)
    default:
      self.replyError(to: request, in: id, "Cannot create \(what) “\(name)” because the enclosing bundle could not be found.")
      return
    }
    guard (path?.components.count ?? 0) + 1 <= Self.newsDepthLimit else {
      self.replyError(to: request, in: id, "Cannot create \(what) “\(name)” because news can't go any deeper there.")
      return
    }
    // As they can now, after finding where it goes.
    guard self.sessions[id]?.access.contains(kind == .bundle ? .canCreateNewsFolders : .canCreateNewsCategories) == true else {
      self.replyError(to: request, in: id, kind == .bundle ? "You can't make news categories on this server." : "You can't make news topics on this server.")
      return
    }
    if let twin = Self.newsTwin(of: name, among: (try? await self.database.newsItems(in: parent)) ?? []) {
      self.replyError(to: request, in: id, "Cannot create \(what) “\(name)” because it would be mistaken for “\(twin.name)”.")
      return
    }
    do {
      _ = try await self.database.makeNewsItem(kind, named: name, in: parent)
    } catch HotlineServerDatabase.Failure.newsItemExists {
      self.replyError(to: request, in: id, "Cannot create \(what) “\(name)” because there is already an item or bundle with that name.")
      return
    } catch HotlineServerDatabase.Failure.newsFull {
      self.replyError(to: request, in: id, "Cannot create \(what) “\(name)” because this server has as many as it keeps.")
      return
    } catch HotlineServerDatabase.Failure.noSuchNewsItem {
      self.replyError(to: request, in: id, "Cannot create \(what) “\(name)” because the enclosing bundle could not be found.")
      return
    } catch {
      self.replyError(to: request, in: id, "Cannot create \(what) “\(name)”.")
      return
    }
    self.reply(to: request, in: id)
    if let session = self.sessions[id] {
      self.activity.note(self.entry(.newsItemMade, about: session, detail: HotlineServerActivity.detail((parentNames + [name]).joined(separator: "/"), kind == .bundle ? "category" : "topic")))
    }
  }

  /// 380: a bundle or category, with everything in it, by its path. Whether it's there isn't
  /// said to someone who can delete neither.
  func deleteNewsItem(_ request: HotlineTransaction, from id: Int) async {
    guard self.newsIsOn(request, from: id) else {
      return
    }
    guard let session = self.sessions[id] else {
      return
    }
    guard !session.access.isDisjoint(with: [.canDeleteNewsFolders, .canDeleteNewsCategories]) else {
      self.replyError(to: request, in: id, "You can't delete news categories or topics on this server.")
      return
    }
    guard case .item(let item, let names) = await self.newsTarget(request.getField(type: .newsPath), from: id) else {
      self.replyError(to: request, in: id, "Cannot delete news item because it could not be found.")
      return
    }
    guard self.sessions[id]?.access.contains(item.kind == .bundle ? .canDeleteNewsFolders : .canDeleteNewsCategories) == true else {
      self.replyError(to: request, in: id, item.kind == .bundle ? "You can't delete news categories on this server." : "You can't delete news topics on this server.")
      return
    }
    do {
      try await self.database.deleteNewsItem(id: item.id)
    } catch {
      self.replyError(to: request, in: id, "News item could not be deleted.")
      return
    }
    self.reply(to: request, in: id)
    if let session = self.sessions[id] {
      self.activity.note(self.entry(.newsItemDeleted, about: session, detail: HotlineServerActivity.detail(names.joined(separator: "/"), item.kind == .bundle ? "category" : "topic")))
    }
  }

  // MARK: - For the App

  /// Makes a category, which the protocol calls a bundle, or a topic, which it calls a category,
  /// in a bundle, or at the top for 0, as the server's host can, by a name tidied as anyone's is,
  /// noting it, and gives it back.
  @discardableResult
  public func makeNewsItem(_ kind: HotlineServerNewsItem.Kind, named typed: String, in parent: Int64) async throws -> HotlineServerNewsItem {
    let name = try Self.newsName(typed).get()
    let place = try await self.newsBundlePath(parent)
    guard place.count + 1 <= Self.newsDepthLimit else {
      throw NewsEditFailure.tooDeep
    }
    if let twin = Self.newsTwin(of: name, among: try await self.database.newsItems(in: parent)) {
      throw NewsEditFailure.mistakenFor(name, twin.name)
    }
    let item: HotlineServerNewsItem
    do {
      item = try await self.database.makeNewsItem(kind, named: name, in: parent)
    } catch {
      throw Self.newsEditFailure(error, name: name)
    }
    self.noteNewsEdit(.newsItemMade, (place + [name]).joined(separator: "/"), Self.newsWord(for: kind))
    return item
  }

  /// Renames a category or topic, as the server's host can, by a name tidied as anyone's is,
  /// noting it, and gives it back as it is now. Clients see the new name when they next list it.
  @discardableResult
  public func renameNewsItem(_ item: HotlineServerNewsItem, to typed: String) async throws -> HotlineServerNewsItem {
    let name = try Self.newsName(typed).get()
    guard let current = try await self.database.newsItem(id: item.id), let path = try await self.database.newsPath(of: item.id) else {
      throw NewsEditFailure.gone
    }
    guard name != current.name else {
      return current
    }
    if let twin = Self.newsTwin(of: name, among: try await self.database.newsItems(in: current.parent), except: current.id) {
      throw NewsEditFailure.mistakenFor(name, twin.name)
    }
    let renamed: HotlineServerNewsItem
    do {
      renamed = try await self.database.renameNewsItem(id: current.id, to: name)
    } catch {
      throw Self.newsEditFailure(error, name: name)
    }
    self.noteNewsEdit(.newsItemRenamed, path.joined(separator: "/"), name, Self.newsWord(for: current.kind))
    return renamed
  }

  /// Moves categories and topics, with everything in them, into a category, or to the top for 0,
  /// as the server's host can, noting each. It stops at the first that can't go, saying why, with
  /// those before it moved. Clients see them where they are when they next list them.
  public func moveNewsItems(_ items: [HotlineServerNewsItem], into parent: Int64) async throws {
    let place = try await self.newsBundlePath(parent)
    for item in items {
      guard let current = try await self.database.newsItem(id: item.id), let path = try await self.database.newsPath(of: item.id) else {
        throw NewsEditFailure.gone
      }
      guard current.parent != parent else {
        continue
      }
      if let twin = Self.newsTwin(of: current.name, among: try await self.database.newsItems(in: parent), except: current.id) {
        throw NewsEditFailure.mistakenFor(current.name, twin.name)
      }
      do {
        _ = try await self.database.moveNewsItem(id: current.id, into: parent)
      } catch {
        throw Self.newsEditFailure(error, name: current.name)
      }
      self.noteNewsEdit(.newsItemMoved, path.joined(separator: "/"), place.joined(separator: "/"), Self.newsWord(for: current.kind))
    }
  }

  /// Deletes categories and topics, with everything in them, as the server's host can, noting
  /// each. One that's already gone, as it was in one deleted before it, is passed over.
  public func deleteNewsItems(_ items: [HotlineServerNewsItem]) async throws {
    for item in items {
      guard let path = try await self.database.newsPath(of: item.id) else {
        continue
      }
      try await self.database.deleteNewsItem(id: item.id)
      self.noteNewsEdit(.newsItemDeleted, path.joined(separator: "/"), Self.newsWord(for: item.kind))
    }
  }

  /// Deletes articles from topics, each with its replies, as Hotline's own delete does, as the
  /// server's host can, noting each. One that's already gone, as it replied to one deleted before
  /// it, is passed over.
  public func deleteNewsArticles(_ articles: [(topic: Int64, number: Int64)]) async throws {
    for (topic, number) in articles {
      guard let path = try await self.database.newsPath(of: topic),
            let article = try await self.database.newsArticle(in: topic, number: number),
            try await self.database.deleteNewsArticle(in: topic, number: number, withReplies: true) else {
        continue
      }
      self.noteNewsEdit(.articleDeleted, path.joined(separator: "/"), article.title.text, "replies")
    }
  }

  /// Why something in the news couldn't be made, renamed, moved or deleted from the app.
  public enum NewsEditFailure: LocalizedError, Equatable {
    /// There's no name.
    case noName
    /// It's too long, or has characters that can't be used, tidied as it would have been kept.
    case unusableName(String)
    /// Something there already has that name, in any case.
    case nameTaken(String)
    /// It would be mistaken for something there, as classic Hotline writes names.
    case mistakenFor(String, String)
    /// News can't go any deeper there.
    case tooDeep
    /// There's no room for more there, or in all.
    case full
    /// A category can't go into itself, or into what's in it.
    case intoItself
    /// It, or where it was going, is no longer in the news.
    case gone

    public var errorDescription: String? {
      switch self {
      case .noName:
        "Give it a name."
      case .unusableName(let name):
        "“\(name)” is too long, or has characters that can't be used."
      case .nameTaken(let name):
        "There's already something called “\(name)” there."
      case .mistakenFor(let name, let twin):
        "“\(name)” would look the same as “\(twin)” in classic Hotline."
      case .tooDeep:
        "News can't go any deeper there."
      case .full:
        "There's no room for more there."
      case .intoItself:
        "A category can't go inside itself."
      case .gone:
        "It's no longer in your server's news."
      }
    }
  }

  // MARK: -

  /// A name for a category or topic as it's typed, tidied as names in the news are kept, or why
  /// it can't be one: there's none, or tidying takes more out than spaces around it, as it's too
  /// long or has characters that can't be used.
  static func newsName(_ typed: String) -> Result<String, NewsEditFailure> {
    let name = HotlineServerText.name(typed, limit: (characters: Self.newsNameLimit, bytes: HotlineServerNewsWire.stringLimit))
    guard !name.isEmpty else {
      return .failure(.noName)
    }
    guard name == typed.trimmingCharacters(in: .whitespaces) else {
      return .failure(.unusableName(name))
    }
    return .success(name)
  }

  /// Something among `items`, but `except`, that classic clients, and Hotline's own paths,
  /// couldn't tell from `name`, as both write names in Mac OS Roman, with "?" for what it can't
  /// spell, when it isn't the same name.
  static func newsTwin(of name: String, among items: [HotlineServerNewsItem], except: Int64? = nil) -> HotlineServerNewsItem? {
    let roman = HotlineTextEncoding.macOSRoman.bytes(name)
    return items.first { $0.id != except && HotlineTextEncoding.macOSRoman.bytes($0.name) == roman && Self.newsKey($0.name) != Self.newsKey(name) }
  }

  /// The names on the way to a bundle, its own last, or none for the top. Throws `gone` when it's
  /// not a bundle in the news.
  private func newsBundlePath(_ id: Int64) async throws -> [String] {
    guard id != 0 else {
      return []
    }
    guard try await self.database.newsItem(id: id)?.kind == .bundle, let path = try await self.database.newsPath(of: id) else {
      throw NewsEditFailure.gone
    }
    return path
  }

  /// What the database said, as the host's told it.
  private static func newsEditFailure(_ error: any Error, name: String) -> any Error {
    switch error as? HotlineServerDatabase.Failure {
    case .newsItemExists:
      NewsEditFailure.nameTaken(name)
    case .noSuchNewsItem:
      NewsEditFailure.gone
    case .newsFull:
      NewsEditFailure.full
    case .newsMoveInside:
      NewsEditFailure.intoItself
    case .newsTooDeep:
      NewsEditFailure.tooDeep
    default:
      error
    }
  }

  /// What the host did to the news, for the activity, as theirs.
  private func noteNewsEdit(_ kind: HotlineServerActivity.Kind, _ parts: String...) {
    self.activity.note(HotlineServerActivity(kind: kind, detail: HotlineServerActivity.detail(parts), actor: HotlineServerVisitor.host))
  }

  /// What Hotline calls each kind: a bundle's a category, and a category a topic.
  static func newsWord(for kind: HotlineServerNewsItem.Kind) -> String {
    kind == .bundle ? "category" : "topic"
  }

  /// What a news path in a request leads to.
  enum NewsTarget {
    /// The top of the news, for no path.
    case top
    /// Something in the news, with the names of everything on the way to it, its own last.
    case item(HotlineServerNewsItem, names: [String])
    case notFound
  }

  /// What `field`, a news path, names: each part matched as a client would have it from a list,
  /// in UTF-8 or as it writes, or in lossy Mac OS Roman, through bundles to the last.
  func newsTarget(_ field: HotlineTransactionField?, from id: Int) async -> NewsTarget {
    guard let path = HotlineServerShare.Path(field: field), path.components.count <= Self.newsDepthLimit else {
      return .notFound
    }
    var parent: Int64 = 0
    var found: HotlineServerNewsItem?
    var names: [String] = []
    for (index, part) in path.components.enumerated() {
      guard let items = try? await self.database.newsItems(in: parent),
            let encoding = self.sessions[id]?.textEncoding,
            let match = HotlineServerShare.match(part, among: items.map(\.name), encoding: encoding) else {
        return .notFound
      }
      let item = items[match]
      // Only a bundle has anything in it.
      guard index == path.components.count - 1 || item.kind == .bundle else {
        return .notFound
      }
      found = item
      parent = item.id
      names.append(item.name)
    }
    return found.map { NewsTarget.item($0, names: names) } ?? .top
  }

  /// How names are told apart in news, as the database does.
  static func newsKey(_ name: String) -> String {
    HotlineServerDatabase.newsKey(for: name)
  }

  /// Whether there's news, saying it's off when there isn't.
  private func newsIsOn(_ request: HotlineTransaction, from id: Int) -> Bool {
    guard self.configuration.hasNews else {
      self.replyError(to: request, in: id, Self.newsIsOff)
      return false
    }
    return true
  }

  /// Whether someone can read news, saying why not when they can't.
  private func canReadNews(_ request: HotlineTransaction, from id: Int) -> Bool {
    guard let session = self.sessions[id] else {
      return false
    }
    guard session.access.contains(.canReadMessageBoard) else {
      self.replyError(to: request, in: id, "You can't read news on this server.")
      return false
    }
    return true
  }
}
#endif
