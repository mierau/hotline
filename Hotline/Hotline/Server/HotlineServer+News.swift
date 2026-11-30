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
  /// The most feeds a category takes articles from, and the most a server checks, in all.
  static let newsFeedsPerTopic = 10
  static let newsFeedsLimit = 100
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
      self.replyError(to: request, in: id, "That category isn't there anymore.")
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
      self.replyError(to: request, in: id, "That topic isn't there anymore.")
      return
    }
    guard let list = await self.articleList(of: category, for: id) else {
      return
    }
    self.reply(to: request, in: id) { reply, _ in
      reply.setFieldData(type: .newsArticleListData, val: list)
    }
    // Answered with what's here, and what's new of its feed is there next time.
    self.checkFeedIfStale(category)
  }

  /// A topic's list of articles as it's sent to `id`, made once for each way people read it, and
  /// kept until the news changes, as everyone who opens the topic asks for it. Words are hidden
  /// only in what's sent. Nil when they've gone.
  private func articleList(of topic: HotlineServerNewsItem, for id: Int) async -> Data? {
    let version = await self.database.newsVersion
    let key = SentKey(version: version, hidesWords: self.configuration.hidesOffensiveWords, timeZone: TimeZone.current.identifier)
    guard let encoding = self.sessions[id]?.textEncoding else {
      return nil
    }
    let listKey = NewsListKey(topic: topic.id, encoding: encoding)
    if let sent = self.newsListsSent, sent.key == key, let list = sent.lists[listKey] {
      return list
    }
    guard let articles = try? await self.database.newsArticles(in: topic.id) else {
      return HotlineServerNewsWire.list(of: [], in: encoding)
    }
    let list = HotlineServerNewsWire.list(of: articles, in: encoding) { self.hidingWords($0) }
    var lists = self.newsListsSent.flatMap { $0.key == key ? $0.lists : nil } ?? [:]
    if lists.count >= Self.newsListsKept {
      lists.removeAll()
    }
    lists[listKey] = list
    self.newsListsSent = (key, lists)
    return list
  }

  /// The most topics' lists kept at once, as they're made again when they're asked for.
  static let newsListsKept = 64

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
      self.replyError(to: request, in: id, "That topic isn't there anymore.")
      return
    }
    let number = Int64(request.getField(type: .newsArticleID)?.getInteger() ?? 0)
    let flavor = request.getField(type: .newsArticleDataFlavor).map { String(decoding: $0.data, as: UTF8.self) } ?? HotlineServerNewsWire.flavor
    guard flavor == HotlineServerNewsWire.flavor,
          let article = (try? await self.database.newsArticle(in: category.id, number: number)).map({ self.hidingWords($0) }),
          let body = article.body else {
      self.replyError(to: request, in: id, "That article isn't there anymore.")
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
      self.replyError(to: request, in: id, "That topic isn't there anymore.")
      return
    }
    // As they can now, after finding it.
    guard self.sessions[id]?.access.contains(.canPostMessageBoard) == true else {
      self.replyError(to: request, in: id, "You can't post news on this server.")
      return
    }
    // In a topic where only admins start threads, as in one its feeds fill, everyone else only
    // replies, to what's there, as a reply to nothing starts a thread. Admins are those who can
    // delete articles.
    let isAdmin = self.sessions[id]?.access.contains(.canDeleteNewsArticles) == true
    if category.onlyAdminsStartThreads || category.hasFeed, !isAdmin {
      let replyingTo = Int64(request.getField(type: .newsArticleID)?.getInteger() ?? 0)
      guard replyingTo != 0 else {
        let reason = category.onlyAdminsStartThreads
          ? "Only admins can start threads in “\(category.name)”. You can reply to what's there."
          : "Articles in “\(category.name)” come from a feed, so you can only reply to them."
        self.replyError(to: request, in: id, reason)
        return
      }
      guard (try? await self.database.hasNewsArticle(in: category.id, number: replyingTo)) == true else {
        self.replyError(to: request, in: id, "The article you're replying to isn't there anymore.")
        return
      }
    }
    let bodyField = request.getField(type: .newsArticleData)
    guard (bodyField?.data.count ?? 0) <= Self.newsArticleLimit else {
      self.replyError(to: request, in: id, "That article is too long for this server.")
      return
    }
    guard let body = self.said(bodyField, limit: Self.newsArticleLimit, from: id).map({ HotlineServerText.text($0, limit: Self.newsArticleLimit) }),
          !body.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      self.replyError(to: request, in: id, "There's nothing in that article.")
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
      self.replyError(to: request, in: id, "That topic isn't there anymore.")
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
      self.replyError(to: request, in: id, "That topic isn't there anymore.")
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
      self.replyError(to: request, in: id, "That article isn't there anymore.")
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
    let what = kind == .bundle ? "category" : "topic"
    guard session.access.contains(kind == .bundle ? .canCreateNewsFolders : .canCreateNewsCategories) else {
      self.replyError(to: request, in: id, kind == .bundle ? "You can't make news categories on this server." : "You can't make news topics on this server.")
      return
    }
    let field = request.getField(type: kind == .bundle ? .fileName : .newsCategoryName)
    let name: String
    switch Self.newsName(self.said(field, limit: 1_024, from: id)?.text ?? "") {
    case .success(let named):
      name = named
    case .failure(.unusableName):
      self.replyError(to: request, in: id, "That name is too long or has characters that can't be used. Names can be up to \(Self.newsNameLimit) characters.")
      return
    case .failure:
      self.replyError(to: request, in: id, "A \(what) needs a name.")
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
      self.replyError(to: request, in: id, "The category it goes in isn't there anymore.")
      return
    }
    guard (path?.components.count ?? 0) + 1 <= Self.newsDepthLimit else {
      self.replyError(to: request, in: id, "News can't go any deeper there.")
      return
    }
    // As they can now, after finding where it goes.
    guard self.sessions[id]?.access.contains(kind == .bundle ? .canCreateNewsFolders : .canCreateNewsCategories) == true else {
      self.replyError(to: request, in: id, kind == .bundle ? "You can't make news categories on this server." : "You can't make news topics on this server.")
      return
    }
    if let twin = Self.newsTwin(of: name, among: (try? await self.database.newsItems(in: parent)) ?? []) {
      self.replyError(to: request, in: id, "“\(name)” would be mixed up with “\(twin.name)”, which is already there.")
      return
    }
    do {
      _ = try await self.database.makeNewsItem(kind, named: name, in: parent)
    } catch HotlineServerDatabase.Failure.newsItemExists {
      self.replyError(to: request, in: id, "Something named “\(name)” is already there.")
      return
    } catch HotlineServerDatabase.Failure.newsFull {
      self.replyError(to: request, in: id, "This server has as many categories and topics as it can keep.")
      return
    } catch HotlineServerDatabase.Failure.noSuchNewsItem {
      self.replyError(to: request, in: id, "The category it goes in isn't there anymore.")
      return
    } catch {
      self.replyError(to: request, in: id, "“\(name)” couldn't be made.")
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
      self.replyError(to: request, in: id, "That category or topic isn't there anymore.")
      return
    }
    guard self.sessions[id]?.access.contains(item.kind == .bundle ? .canDeleteNewsFolders : .canDeleteNewsCategories) == true else {
      self.replyError(to: request, in: id, item.kind == .bundle ? "You can't delete news categories on this server." : "You can't delete news topics on this server.")
      return
    }
    do {
      try await self.database.deleteNewsItem(id: item.id)
    } catch {
      self.replyError(to: request, in: id, "“\(item.name)” couldn't be deleted.")
      return
    }
    self.reply(to: request, in: id)
    if let session = self.sessions[id] {
      self.activity.note(self.entry(.newsItemDeleted, about: session, detail: HotlineServerActivity.detail(names.joined(separator: "/"), item.kind == .bundle ? "category" : "topic")))
    }
  }

  // MARK: - For the App

  /// Makes a category, which the protocol calls a bundle, or a topic, which it calls a category,
  /// in a bundle, or at the top for 0, at `index` among what's there, or after it all for nil, as
  /// the server's host can, by a name tidied as anyone's is, noting it, and gives it back.
  @discardableResult
  public func makeNewsItem(_ kind: HotlineServerNewsItem.Kind, named typed: String, in parent: Int64, at index: Int? = nil) async throws -> HotlineServerNewsItem {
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
      item = try await self.database.makeNewsItem(kind, named: name, in: parent, index: index)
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
  /// as the server's host can, noting each that changes places, after what's there, or at `index`
  /// among what's there that isn't being moved, in the order given, which arranges those already
  /// there. It stops at the first that can't go, saying why, with those before it moved. Clients
  /// see them where they are when they next list them.
  public func moveNewsItems(_ items: [HotlineServerNewsItem], into parent: Int64, at index: Int? = nil) async throws {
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
    if let index {
      try await self.database.placeNewsItems(items.map(\.id), in: parent, at: index)
    }
  }

  /// Has only admins start threads in a topic, those who can delete articles, with everyone else
  /// replying, or everyone who can post, as the server's host can, and gives it back as it is now.
  @discardableResult
  public func setOnlyAdminsStartThreads(_ only: Bool, in topic: HotlineServerNewsItem) async throws -> HotlineServerNewsItem {
    guard topic.kind == .category else {
      throw NewsEditFailure.gone
    }
    do {
      return try await self.database.setOnlyAdminsStartThreads(only, in: topic.id)
    } catch HotlineServerDatabase.Failure.noSuchNewsItem {
      throw NewsEditFailure.gone
    }
  }

  /// Puts what's in a category, or at the top for 0, in order by name, as the Finder sorts names,
  /// as the server's host can. Clients see it that way when they next list it.
  public func sortNewsItems(in parent: Int64) async throws {
    _ = try await self.newsBundlePath(parent)
    try await self.database.sortNewsItems(in: parent)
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

  // MARK: - Feeds

  /// How feeds are fetched from now on: as a test has them, or as an app that never reaches out
  /// does, by refusing.
  public func setFeedFetch(_ fetch: @escaping HotlineServerFeedFetch) {
    self.feedFetch = fetch
  }

  /// A topic's feeds, in the order they were given it.
  public func newsFeeds(for topic: Int64) async throws -> [HotlineServerNewsFeed] {
    try await self.database.newsFeeds(in: topic)
  }

  /// Gives a topic a feed, by its address as typed, or a website's, whose page says where its feed
  /// is, beside any it has, once it's been read, so only one that works is added, putting in
  /// what's there, and gives it back as it is then. Added again, what it brought in before is
  /// made again from what it says now, in case it was read wrongly the first time.
  /// Throws why the address can't be a feed's, or what's there couldn't be read as one, why the
  /// topic can't take it, and `NewsEditFailure.gone` for a topic that's gone.
  @discardableResult
  public func addNewsFeed(_ address: String, to topic: HotlineServerNewsItem) async throws -> HotlineServerNewsFeed {
    guard topic.kind == .category else {
      throw HotlineServerFeedFailure.notATopic
    }
    guard let typed = HotlineServerFeeds.typedAddress(address) else {
      throw HotlineServerFeedFailure.unusableAddress
    }
    // Not fetched at all when the topic has it already, or has as many as it takes.
    let current = try await self.database.newsFeeds(in: topic.id)
    if let same = current.first(where: { $0.url.absoluteString == typed.absoluteString }) {
      guard same.isPaused else {
        throw HotlineServerFeedFailure.alreadyAdded
      }
    } else if current.count >= Self.newsFeedsPerTopic {
      throw HotlineServerFeedFailure.topicFeedsFull
    }
    let found = try await self.findFeed(at: typed)
    let feed: HotlineServerNewsFeed
    do {
      feed = try await self.database.addNewsFeed(found.url, to: topic.id)
    } catch HotlineServerDatabase.Failure.noSuchNewsItem {
      throw NewsEditFailure.gone
    }
    // Put in from what was read, as it's just been fetched.
    _ = try? await self.checkFeed(feed.id, waiting: true, read: found.response, refreshing: true)
    return try await self.database.newsFeed(id: feed.id) ?? feed
  }

  /// Where a feed is, from an address that's been typed, and what it gave back: the address
  /// itself, when it's a feed, or for a web page, the first that can be read of the feeds it names
  /// in its head, then those it links to, then the usual places on its site. One on another site
  /// is only fetched as a redirect would be: with https, on the internet, not this Mac or its
  /// network. Throws why it isn't a feed, or couldn't be read, or none could be found.
  private func findFeed(at url: URL) async throws -> (url: URL, response: HotlineServerFeedResponse) {
    let response = try await self.fetchFeed(url)
    let body = response.body
    let base = response.url ?? url
    let contentType = response.contentType
    let page = try await HotlineServerWork.run { () throws -> (named: [URL], linked: [URL])? in
      if (try? HotlineServerFeeds.read(body)) != nil {
        return nil
      }
      guard HotlineServerFeeds.isPage(body, contentType: contentType) else {
        throw HotlineServerFeedFailure.notAFeed
      }
      return HotlineServerFeeds.feedLinks(inPage: body, at: base)
    }
    guard let page else {
      return (url, response)
    }
    let followed = (page.named + page.linked).filter { $0.host() == base.host() || HotlineServerFeeds.allowsRedirect(to: $0) }
    var tried: [URL] = []
    for candidate in followed + HotlineServerFeeds.usualFeedAddresses(at: base) where !tried.contains(candidate) {
      tried.append(candidate)
    }
    var failure: (any Error)?
    for candidate in tried.prefix(HotlineServerFeeds.feedCandidateLimit) {
      do {
        let found = try await self.fetchFeed(candidate)
        let body = found.body
        try await HotlineServerWork.run {
          _ = try HotlineServerFeeds.read(body)
        }
        return (candidate, found)
      } catch {
        failure = failure ?? error
      }
    }
    // Why the first feed the page named, or linked to, couldn't be read, or that it had none to
    // be found.
    throw followed.isEmpty ? HotlineServerFeedFailure.noFeedOnPage : failure ?? HotlineServerFeedFailure.noFeedOnPage
  }

  /// What's at a feed's address, fetched afresh, or why it couldn't be.
  private func fetchFeed(_ url: URL) async throws -> HotlineServerFeedResponse {
    let response: HotlineServerFeedResponse
    do {
      response = try await self.feedFetch(HotlineServerFeeds.request(for: url, etag: nil, lastModified: nil))
    } catch {
      throw HotlineServerFeeds.reason(for: error)
    }
    guard (200..<300).contains(response.status) else {
      throw HotlineServerFeedFailure.status(response.status)
    }
    guard response.body.count <= HotlineServerFeeds.sizeLimit else {
      throw HotlineServerFeedFailure.tooBig
    }
    return response
  }

  /// Takes a feed away from its topic, keeping what came from it, and what was seen of it, so it
  /// doesn't come in again if it's given back. A check of it is stopped.
  public func removeNewsFeed(_ feed: HotlineServerNewsFeed) async throws {
    self.checkingFeeds.removeValue(forKey: feed.id)?.cancel()
    try await self.database.removeNewsFeed(feed.id)
  }

  /// Checks a feed now, as the host asks, putting in what's new, as threads, and says how many
  /// came in. One that came from a backup starts being checked by itself from now on, as the
  /// host's seen where it's from. Why it couldn't be checked is kept, for the host to see, and
  /// thrown.
  @discardableResult
  public func checkNewsFeed(_ feed: HotlineServerNewsFeed) async throws -> Int {
    try await self.database.resumeNewsFeed(feed.id)
    return try await self.checkFeed(feed.id, waiting: true)
  }

  /// Checks every feed of a topic now, as the host asks, one after another, and says how many
  /// articles came in. Once they've all been tried, why the first that couldn't be checked
  /// couldn't is thrown, as it's kept for each.
  @discardableResult
  public func checkNewsFeeds(in topic: Int64) async throws -> Int {
    var added = 0
    var failure: (any Error)?
    for feed in try await self.database.newsFeeds(in: topic) {
      do {
        added += try await self.checkNewsFeed(feed)
      } catch {
        failure = failure ?? error
      }
    }
    if let failure {
      throw failure
    }
    return added
  }

  /// How many feeds are checked at once, at most, whoever asks.
  static let feedChecksAtOnce = 2

  /// Checks a feed: one check of a feed at a time, as asked for again meanwhile, that one's waited
  /// for, and no more than `feedChecksAtOnce` feeds at once, waiting a turn, or for nil `waiting`,
  /// not checked at all when there isn't one free. With what it gave back just now, `read`, it
  /// isn't fetched again. `refreshing`, what it brought in before is made again too.
  private func checkFeed(_ feed: Int64, waiting: Bool, read: HotlineServerFeedResponse? = nil, refreshing: Bool = false) async throws -> Int {
    if let checking = self.checkingFeeds[feed] {
      return try await checking.value.get()
    }
    guard waiting || self.feedChecksGoing < Self.feedChecksAtOnce else {
      return 0
    }
    let checking = HotlineServerWork.task { [weak self] () async -> Result<Int, any Error> in
      guard let self else {
        return .failure(CancellationError())
      }
      return await self.checkFeedInTurn(feed, read: read, refreshing: refreshing)
    }
    self.checkingFeeds[feed] = checking
    let result = await checking.value
    if self.checkingFeeds[feed] == checking {
      self.checkingFeeds[feed] = nil
    }
    return try result.get()
  }

  private func checkFeedInTurn(_ feed: Int64, read: HotlineServerFeedResponse?, refreshing: Bool) async -> Result<Int, any Error> {
    while self.feedChecksGoing >= Self.feedChecksAtOnce {
      await withCheckedContinuation { self.feedChecksWaiting.append($0) }
      if Task.isCancelled {
        return .failure(CancellationError())
      }
    }
    self.feedChecksGoing += 1
    defer {
      self.feedChecksGoing -= 1
      if !self.feedChecksWaiting.isEmpty {
        self.feedChecksWaiting.removeFirst().resume()
      }
    }
    do {
      return .success(try await self.checkFeedNow(feed, read: read, refreshing: refreshing))
    } catch {
      return .failure(error)
    }
  }

  /// Fetches a feed, with what it said last time, unless it's just been fetched, `read`, and puts
  /// in what's new of it in its topic: what isn't known already, made into articles, away from
  /// the server's queue, as a big feed takes a moment. It's noted as checked when it's done, with
  /// why it couldn't be, unless it was stopped, and when it's due again: later for each failure in
  /// a row, and as late as the feed, or its server, asks. `refreshing`, what's still there of what
  /// it brought in before is made again, in its place.
  private func checkFeedNow(_ id: Int64, read fetched: HotlineServerFeedResponse? = nil, refreshing: Bool = false) async throws -> Int {
    guard let feed = try await self.database.newsFeedToCheck(id) else {
      throw NewsEditFailure.gone
    }
    let topic = feed.topic
    let url = feed.url
    let now = Date.now
    // How long its server asks to be left, when it turned the check away.
    var retryAfter: TimeInterval?
    do {
      let response: HotlineServerFeedResponse
      if let fetched {
        response = fetched
      } else {
        do {
          response = try await self.feedFetch(HotlineServerFeeds.request(for: url, etag: feed.etag, lastModified: feed.lastModified))
        } catch {
          throw Task.isCancelled ? CancellationError() : HotlineServerFeeds.reason(for: error)
        }
      }
      try Task.checkCancellation()
      // Unchanged since last time.
      if response.status == 304 {
        let checked = Date.now
        try await self.database.noteNewsFeedChecked(id, url: url, at: checked, problem: nil, timing: Self.feedTiming(at: checked, feedWait: feed.wait, response: response))
        return 0
      }
      guard (200..<300).contains(response.status) else {
        retryAfter = response.retryAfter
        throw HotlineServerFeedFailure.status(response.status)
      }
      guard response.body.count <= HotlineServerFeeds.sizeLimit else {
        throw HotlineServerFeedFailure.tooBig
      }
      let body = response.body
      let read = try await HotlineServerWork.run { () throws -> (feed: HotlineServerFeeds.Feed, entries: [(identity: Data, entry: HotlineServerFeeds.Entry)]) in
        let read = try HotlineServerFeeds.read(body)
        let entries = HotlineServerFeeds.oldestFirst(read.entries).compactMap { entry in
          HotlineServerFeeds.identity(of: entry, at: url).map { (identity: $0, entry: entry) }
        }
        return (read, entries)
      }
      try Task.checkCancellation()
      let seen = try await self.database.newsFeedSeen(topic, among: read.entries.map(\.identity))
      let fresh = read.entries.filter { !seen.contains($0.identity) }
      // Those it brought in before, made again, when they're being refreshed.
      let again = refreshing ? read.entries.filter { seen.contains($0.identity) } : []
      let made = try await HotlineServerWork.run { () -> (title: String?, articles: [HotlineServerDatabase.FeedArticle], again: [HotlineServerDatabase.FeedArticle]) in
        let poster = HotlineServerFeeds.poster(of: read.feed, at: url)
        func articles(_ entries: [(identity: Data, entry: HotlineServerFeeds.Entry)]) -> [HotlineServerDatabase.FeedArticle] {
          entries.map { fresh in
            let article = HotlineServerFeeds.article(from: fresh.entry, poster: poster, at: url, now: now)
            return HotlineServerDatabase.FeedArticle(
              identity: fresh.identity,
              title: HotlineServerText.fitting(HotlineServerText.name(HotlineServerText.Said(article.title), limit: (characters: 255, bytes: 1_024)), characters: 255, bytes: HotlineServerNewsWire.stringLimit),
              poster: HotlineServerText.fitting(HotlineServerText.name(article.poster), characters: 255, bytes: HotlineServerNewsWire.stringLimit),
              posted: article.posted,
              body: HotlineServerText.text(HotlineServerText.Said(article.text), limit: Self.newsArticleLimit)
            )
          }
        }
        let title = read.feed.title.map { HotlineServerText.name(HotlineServerFeeds.oneLine(HotlineServerFeeds.text(fromHTML: HotlineServerFeeds.cut($0, to: HotlineServerFeeds.nameInputLimit))), limit: (characters: 255, bytes: 1_024)) }
        return (title?.isEmpty == false ? title : nil, articles(fresh), articles(again))
      }
      try Task.checkCancellation()
      let checked = Date.now
      let timing = Self.feedTiming(at: checked, feedWait: read.feed.wait, response: response)
      let imported = try await self.database.importNewsFeed(id, into: topic, url: url, articles: made.articles, title: made.title, etag: response.etag, lastModified: response.lastModified, at: checked, timing: timing)
      if imported.added > 0, let path = try await self.database.newsPath(of: topic) {
        self.activity.note(HotlineServerActivity(kind: .newsFeedImported, detail: HotlineServerActivity.detail(path.joined(separator: "/"), url.host() ?? url.absoluteString), count: imported.added))
      }
      if !made.again.isEmpty {
        _ = try await self.database.refreshNewsArticles(in: topic, from: made.again)
      }
      return imported.added
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      let checked = Date.now
      let failures = min(feed.failures, 1_000) + 1
      let waits = HotlineServerFeeds.waits(failures: failures, asked: retryAfter)
      let timing = HotlineServerDatabase.FeedTiming(due: checked + waits.alone, openedDue: checked + waits.opened, failures: failures, feedWait: feed.wait)
      try? await self.database.noteNewsFeedChecked(id, url: url, at: checked, problem: error.localizedDescription, timing: timing)
      throw error
    }
  }

  /// When a feed that's just been read, or hasn't changed, is due again: as long as it asks to be
  /// left, by what it says of itself, or how long its server says it's fresh, whichever's longer.
  private static func feedTiming(at date: Date, feedWait: TimeInterval?, response: HotlineServerFeedResponse) -> HotlineServerDatabase.FeedTiming {
    let waits = HotlineServerFeeds.waits(failures: 0, asked: [feedWait, response.freshFor].compactMap { $0 }.max())
    return HotlineServerDatabase.FeedTiming(due: date + waits.alone, openedDue: date + waits.opened, failures: 0, feedWait: feedWait)
  }

  /// Checks each feed as it comes due, one after another, from as the server starts, while there's
  /// news, until the server's gone, so one checked a moment ago isn't checked again as the server's
  /// turned off and on.
  func startCheckingFeeds() {
    self.feedChecking?.cancel()
    self.feedChecking = HotlineServerWork.task { [weak self] in
      while !Task.isCancelled {
        guard let wait = await self?.checkFeedsDue() else {
          return
        }
        try? await Task.sleep(for: .seconds(wait))
      }
    }
  }

  /// Stops checking feeds, and every check going or waiting, as the server stops.
  func stopCheckingFeeds() {
    self.feedChecking?.cancel()
    self.feedChecking = nil
    for checking in self.checkingFeeds.values {
      checking.cancel()
    }
    self.checkingFeeds.removeAll()
    for waiting in self.feedChecksWaiting {
      waiting.resume()
    }
    self.feedChecksWaiting.removeAll()
  }

  /// Checks every feed that's due, one after another, unless it's waiting for the host, and says
  /// how long until the next one is: at least a minute, and no more than `lookInterval`, for one
  /// that's given a feed meanwhile.
  private func checkFeedsDue() async -> TimeInterval {
    for feed in (try? await self.database.newsFeedsDue(at: .now)) ?? [] {
      guard !Task.isCancelled, self.configuration.hasNews, self.status.isRunning else {
        break
      }
      _ = try? await self.checkFeed(feed, waiting: true)
    }
    let next = (try? await self.database.nextNewsFeedDue()) ?? nil
    return min(HotlineServerFeeds.lookInterval, max(60, (next ?? .distantFuture).timeIntervalSinceNow))
  }

  /// Checks a topic's feeds in the background, as someone opens the topic, those due to be as the
  /// topic's opened, that aren't waiting for the host, so they see what's new of them next time.
  /// Not when as many feeds as are checked at once already are, as they'll be checked again soon.
  private func checkFeedIfStale(_ topic: HotlineServerNewsItem) {
    guard topic.hasFeed, self.configuration.hasNews, self.feedChecksGoing < Self.feedChecksAtOnce else {
      return
    }
    HotlineServerWork.task { [weak self] in
      await self?.checkFeedsInBackground(of: topic.id)
    }
  }

  private func checkFeedsInBackground(of topic: Int64) async {
    guard self.status.isRunning, self.configuration.hasNews else {
      return
    }
    for feed in (try? await self.database.newsFeedsDueAsOpened(in: topic, at: .now)) ?? [] where self.checkingFeeds[feed] == nil {
      _ = try? await self.checkFeed(feed, waiting: false)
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
