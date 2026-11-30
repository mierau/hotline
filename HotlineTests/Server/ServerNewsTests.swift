import Foundation
import NetSocket
import Testing
@testable import Hotline

/// News: bundles of bundles and categories, and categories of articles, threaded, as 1.9 sends
/// them, byte for byte, with what each account can do, and kept to what a server keeps.
@MainActor
struct ServerNewsTests {
  @Test func aNewServerHasOneTopicAndCategoriesHoldTopics() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }

    #expect(try await admin.client.getNewsCategories().map(\.name) == ["General"])
    try await admin.client.newNewsFolder(name: "Games")
    try await admin.client.newNewsCategory(name: "Chess", path: ["Games"])
    // After what's there, as they're made.
    let top = try await admin.client.getNewsCategories()
    #expect(top.map(\.name) == ["General", "Games"])
    #expect(top.map(\.type) == [3, 2])
    #expect(top.last?.count == 1)
    #expect(try await admin.client.getNewsCategories(path: ["Games"]).map(\.name) == ["Chess"])

    await ServerFilesTests.expect("Something named “games” is already there.") {
      try await admin.client.newNewsFolder(name: "games")
    }
    await ServerFilesTests.expect("The category it goes in isn't there anymore.") {
      try await admin.client.newNewsCategory(name: "Openings", path: ["General"])
    }
    // Everything in a bundle goes with it.
    try await admin.client.deleteNewsItem(path: ["Games"])
    #expect(try await admin.client.getNewsCategories().map(\.name) == ["General"])
    #expect(try await local.database.newsCounts().categories == 1)
  }

  @Test func articlesThreadAndReadBackWithTheirNeighbors() async throws {
    // Two people, from two places, as one person posts only so many at once.
    let addresses = TestAddresses()
    let local = try await LocalServer.start(addresses: addresses)
    defer { Task { await local.stop() } }
    addresses.current = "10.0.0.5"
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    addresses.current = "10.0.0.6"
    let bea = try await local.connect(name: "Bea")
    defer { Task { await bea.disconnect() } }

    // 1 and 2 start threads; 3 replies to 1, and 4 to 3.
    try await ada.client.postNewsArticle(title: "First", text: "One\nline two", path: ["General"])
    try await ada.client.postNewsArticle(title: "Second", text: "Two", path: ["General"])
    try await bea.client.postNewsArticle(title: "Re: First", text: "Three", path: ["General"], parentID: 1)
    try await bea.client.postNewsArticle(title: "Re: Re: First", text: "Four", path: ["General"], parentID: 3)

    let articles = try await ada.client.getNewsArticles(path: ["General"])
    #expect(articles.map(\.id) == [1, 3, 4, 2])
    #expect(articles.map(\.parentID) == [0, 1, 3, 0])
    #expect(articles.map(\.username) == ["Ada", "Bea", "Bea", "Ada"])
    #expect(try await ada.client.getNewsArticle(id: 1, path: ["General"]) == "One\nline two")
    #expect(try await local.database.newsItems(in: 0).first?.count == 4)

    // Its neighbors, as a classic client reads them.
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }
    let first = try await Self.article(1, in: ["General"], by: mac)
    #expect(Self.links(of: first) == [0, 2, 0, 3])
    #expect(first.getField(type: .newsArticleData)?.data == Array("One\rline two".utf8))
    #expect(first.getField(type: .newsArticleTitle)?.data == Array("First".utf8))
    let third = try await Self.article(3, in: ["General"], by: mac)
    #expect(Self.links(of: third) == [0, 0, 1, 4])
  }

  @Test func classicClientsGetListsByteForByte() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let mac = try await RawClient.classic(to: local.port, named: Array("Mac".utf8))
    defer { Task { await mac.close() } }

    var list = await mac.transaction(.getNewsCategoryNameList)
    let top = try await mac.request(list)
    let entry = try #require(top.getField(type: .newsCategoryListData15)?.data)
    #expect(Array(entry.prefix(4)) == [0, 3, 0, 0])
    #expect(Array(entry[20..<28]) == [0, 0, 0, 1, 0, 0, 0, 1])
    #expect(Array(entry.suffix(8)) == [7] + Array("General".utf8))

    // An article, with a title and text in Mac OS Roman, "Café".
    var post = await mac.transaction(.postNewsArticle)
    post.fields.append(RawClient.field(.newsPath, Self.path(["General"])))
    post.fields.append(RawClient.field(.newsArticleID, [0, 0, 0, 0]))
    post.fields.append(RawClient.field(.newsArticleTitle, Array("Hi".utf8)))
    post.fields.append(RawClient.field(.newsArticleDataFlavor, Array("text/plain".utf8)))
    post.fields.append(RawClient.field(.newsArticleData, [0x43, 0x61, 0x66, 0x8E, 0x0D, 0x21]))
    #expect(try await mac.request(post).errorCode == 0)

    list = await mac.transaction(.getNewsArticleNameList)
    list.fields.append(RawClient.field(.newsPath, Self.path(["General"])))
    let articles = try #require(try await mac.request(list).getField(type: .newsArticleListData)?.data)
    var expected: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 1, 0, 0]
    expected += [0, 0, 0, 1]
    let date = Array(articles[14..<22])
    expected += date
    expected += [0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
    expected += [2] + Array("Hi".utf8) + [3] + Array("Mac".utf8) + [10] + Array("text/plain".utf8) + [0, 6]
    #expect(articles == expected)
    let year = Calendar(identifier: .gregorian).component(.year, from: .now)
    #expect(Int(date[0]) << 8 | Int(date[1]) == year)
    #expect(date[2] == 0 && date[3] == 0)

    // The topic's counter of posts went up, for 1.9 clients to see what's new.
    let after = try await mac.request(await mac.transaction(.getNewsCategoryNameList))
    #expect(Array(try #require(after.getField(type: .newsCategoryListData15)?.data)[20..<24]) == [0, 0, 0, 2])
    #expect(Array(try #require(after.getField(type: .newsCategoryListData15)?.data)[2..<4]) == [0, 1])
  }

  @Test func deletingAnArticleTakesItsRepliesOrHandsThemOn() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    let general = try #require(try await local.database.newsItems(in: 0).first?.id)
    // 1 starts a thread, 2 and 3 reply to it, and 4 to 2.
    for (number, parent) in [(1, 0), (2, 1), (3, 1), (4, 2)] {
      _ = try await local.database.postNewsArticle(
        in: general, replyingTo: Int64(parent), title: HotlineServerText.Said("Article \(number)"), poster: "Ada",
        login: nil, address: nil, flags: 0, body: HotlineServerText.Said("Text \(number)")
      )
    }

    // Without its replies, its first reply takes its place, and has the rest.
    try await admin.client.deleteNewsArticle(id: 1, path: ["General"], recursive: false)
    var articles = try await admin.client.getNewsArticles(path: ["General"])
    #expect(articles.map(\.id) == [2, 3, 4])
    #expect(articles.map(\.parentID) == [0, 2, 2])

    // With them, the whole thread goes, and no number is used again.
    try await admin.client.deleteNewsArticle(id: 2, path: ["General"], recursive: true)
    #expect(try await admin.client.getNewsArticles(path: ["General"]).isEmpty)
    try await admin.client.postNewsArticle(title: "Again", text: "New", path: ["General"])
    articles = try await admin.client.getNewsArticles(path: ["General"])
    #expect(articles.map(\.id) == [5])
    await ServerFilesTests.expect("That article isn't there anymore.") {
      try await admin.client.deleteNewsArticle(id: 1, path: ["General"])
    }
  }

  @Test func newsNeedsTheAccessForEachThing() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    try await local.database.insert(HotlineServerAccount(login: "quiet", name: "Quiet", access: HotlineUserAccessOptions.guest.subtracting(.canReadMessageBoard)))
    let quiet = try await local.connect(name: "Quiet", login: "quiet")
    defer { Task { await quiet.disconnect() } }
    let guest = try await local.connect(name: "Guest")
    defer { Task { await guest.disconnect() } }

    // Without reading, the list is empty, as Hotline would wait for good on a refusal.
    #expect(try await quiet.client.getNewsCategories().isEmpty)
    await ServerFilesTests.expect("You can't read news on this server.") {
      _ = try await quiet.client.getNewsArticles(path: ["General"])
    }
    await ServerFilesTests.expect("You can't make news topics on this server.") {
      try await guest.client.newNewsCategory(name: "Mine")
    }
    await ServerFilesTests.expect("You can't make news categories on this server.") {
      try await guest.client.newNewsFolder(name: "Mine")
    }
    await ServerFilesTests.expect("You can't delete news categories or topics on this server.") {
      try await guest.client.deleteNewsItem(path: ["General"])
    }
    try await guest.client.postNewsArticle(title: "Hello", text: "Hi", path: ["General"])
    await ServerFilesTests.expect("You can't delete news articles on this server.") {
      try await guest.client.deleteNewsArticle(id: 1, path: ["General"])
    }
    #expect(try await local.database.newsCounts().articles == 1)
  }

  @Test func namesAndPathsMatchAsClientsSendThem() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }

    // Hotline sends paths in Mac OS Roman, with "?" for what that can't spell.
    try await admin.client.newNewsCategory(name: "Café ☕")
    #expect(try await admin.client.getNewsCategories().map(\.name).contains("Café ☕"))
    try await admin.client.postNewsArticle(title: "Hot", text: "Coffee", path: ["Café ☕"])
    #expect(try await admin.client.getNewsArticles(path: ["Café ☕"]).map(\.title) == ["Hot"])

    await ServerFilesTests.expect("That name is too long or has characters that can't be used. Names can be up to 64 characters.") {
      try await admin.client.newNewsCategory(name: "Bad\u{7}Name")
    }
    let long = String(repeating: "a", count: HotlineServer.newsNameLimit + 1)
    await #expect(throws: HotlineClientError.self) {
      try await admin.client.newNewsCategory(name: long)
    }
    // No deeper than a server goes.
    var path: [String] = []
    for level in 1...HotlineServer.newsDepthLimit {
      try await admin.client.newNewsFolder(name: "Level \(level)", path: path)
      path.append("Level \(level)")
    }
    let deepest = path
    await ServerFilesTests.expect("News can't go any deeper there.") {
      try await admin.client.newNewsCategory(name: "Deeper", path: deepest)
    }
  }

  @Test func aTopicTooBigForOneFieldSendsItsNewestThreadsWhole() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let general = try #require(try await local.database.newsItems(in: 0).first?.id)
    let title = String(repeating: "t", count: 250)
    for number in 1...600 {
      // Every other one replies to the one before, so threads are two long.
      _ = try await local.database.postNewsArticle(
        in: general, replyingTo: number % 2 == 0 ? Int64(number - 1) : 0, title: HotlineServerText.Said(title),
        poster: "Ada", login: nil, address: nil, flags: 0, body: HotlineServerText.Said("Text")
      )
    }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let articles = try await ada.client.getNewsArticles(path: ["General"])
    #expect(articles.count > 100 && articles.count < 600)
    // Whole threads, but for the oldest, which may be its start.
    #expect(articles.first?.parentID == 0)
    #expect(articles.last?.id == 600)
    #expect(!articles.contains { $0.id == 1 })
    // Replies follow what they reply to.
    for (index, article) in articles.enumerated() where article.parentID != 0 {
      #expect(articles[index - 1].id == article.parentID)
    }
  }

  @Test func newsIsKeptInACopyOfTheServer() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "News \(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    let database = try HotlineServerDatabase(url: url)
    let games = try await database.makeNewsItem(.bundle, named: "Games", in: 0)
    let chess = try await database.makeNewsItem(.category, named: "Chess", in: games.id)
    for (number, parent) in [(1, 0), (2, 1), (3, 0)] {
      _ = try await database.postNewsArticle(
        in: chess.id, replyingTo: Int64(parent), title: HotlineServerText.Said("Move \(number)"), poster: "Ada",
        login: "ada", address: nil, flags: 0, body: HotlineServerText.Said("e\(number)")
      )
    }
    _ = try await database.deleteNewsArticle(in: chess.id, number: 3, withReplies: true)
    await database.close()

    let contents = try HotlineServerDatabase.readUntrusted(url)
    let copy = try HotlineServerDatabase(url: nil)
    try await copy.insert(contents)
    let top = try await copy.newsItems(in: 0)
    #expect(top.map(\.name) == ["General", "Games"])
    let copiedGames = try #require(top.last)
    let copiedChess = try #require(try await copy.newsItems(in: copiedGames.id).first)
    #expect(copiedChess.name == "Chess")
    #expect(copiedChess.guid == chess.guid)
    let articles = try await copy.newsArticles(in: copiedChess.id)
    #expect(articles.map(\.number) == [1, 2])
    #expect(articles.map(\.parent) == [0, 1])
    // Numbers deleted there aren't used again here either.
    #expect(try await copy.postNewsArticle(in: copiedChess.id, replyingTo: 0, title: HotlineServerText.Said("Next"), poster: "Bea", login: nil, address: nil, flags: 0, body: HotlineServerText.Said("e4")) == 4)
  }

  @Test func newsIsNotedInTheActivity() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    let bea = try await local.connect(name: "Bea")
    defer { Task { await bea.disconnect() } }

    try await admin.client.newNewsFolder(name: "Games")
    try await admin.client.newNewsCategory(name: "Chess", path: ["Games"])
    try await bea.client.postNewsArticle(title: "Hello", text: "Anyone?", path: ["Games", "Chess"])
    try await admin.client.deleteNewsArticle(id: 1, path: ["Games", "Chess"], recursive: true)
    try await admin.client.deleteNewsItem(path: ["Games", "Chess"])
    await local.server.writeActivity()

    let activity = try await local.database.activity(of: nil, limit: 100)
    func line(_ kind: HotlineServerActivity.Kind, shownFor everyone: Bool = false) throws -> HostActivityLine {
      let entry = try #require(activity.first { $0.kind == kind })
      return HostActivityText.line(for: entry, shownFor: everyone ? nil : entry.visitor)
    }
    let posted = try line(.articlePosted, shownFor: true)
    #expect(posted.title == "Bea posted “Hello” to News")
    #expect(posted.subtitle == "In “Games/Chess”")
    #expect(try line(.articleDeleted).title == "Deleted the article “Hello”")
    #expect(try line(.articleDeleted).subtitle == "In “Games/Chess” · with its replies")
    let made = activity.filter { $0.kind == .newsItemMade }.map { HostActivityText.line(for: $0, shownFor: $0.visitor) }
    #expect(Set(made.map(\.title)) == ["Made the category “Games”", "Made the topic “Chess”"])
    #expect(Set(made.compactMap(\.subtitle)) == ["In News", "In “Games”"])
    #expect(try line(.newsItemDeleted).title == "Deleted the topic “Chess”")
    #expect(try line(.newsItemDeleted).subtitle == "In “Games” · with everything in it")
  }

  @Test func aThreadTooBigForOneFieldSendsAsMuchAsFitsFromItsStart() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let general = try #require(try await local.database.newsItems(in: 0).first?.id)
    let title = String(repeating: "r", count: 250)
    for number in 1...400 {
      _ = try await local.database.postNewsArticle(
        in: general, replyingTo: number == 1 ? 0 : 1, title: HotlineServerText.Said(title),
        poster: "Ada", login: nil, address: nil, flags: 0, body: HotlineServerText.Said("Text")
      )
    }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let articles = try await ada.client.getNewsArticles(path: ["General"])
    #expect(articles.first?.id == 1)
    #expect(articles.count > 100 && articles.count < 400)
    #expect(articles.dropFirst().allSatisfy { $0.parentID == 1 })
  }

  @Test func namesClassicClientsCouldntTellApartAreRefused() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    try await admin.client.newNewsCategory(name: "日本")
    await ServerFilesTests.expect("“??” would be mixed up with “日本”, which is already there.") {
      try await admin.client.newNewsCategory(name: "??")
    }
    // Ids are never used again, so one found before a delete can't name what's made after it.
    let japan = try #require(try await local.database.newsItems(in: 0).first { $0.name == "日本" })
    try await local.database.deleteNewsItem(id: japan.id)
    let next = try await local.database.makeNewsItem(.category, named: "Next", in: 0)
    #expect(next.id > japan.id)
  }

  @Test func aCopyKeepsOnlyRepliesToEarlierArticles() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "News \(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    let database = try HotlineServerDatabase(url: url)
    let general = try #require(try await database.newsItems(in: 0).first?.id)
    for (number, parent) in [(1, 0), (2, 1), (3, 3), (4, 9)] {
      // As no server would write them: 3 replies to itself, and 4 to one that's never been.
      try await database.run(
        "INSERT INTO news_articles (topic, number, parent, title, poster, posted, size, body) VALUES (?1, ?2, ?3, 'Title', 'Ada', 1700000000, 4, 'Text')",
        [.integer(general), .integer(Int64(number)), .integer(Int64(parent))]
      )
    }
    await database.close()

    let contents = try HotlineServerDatabase.readUntrusted(url)
    #expect(contents.newsArticles.map(\.article.parent) == [0, 1, 0, 0])
  }

  @Test func newsTurnedOffListsNothingRefusesTheRestAndKeepsItAll() async throws {
    let local = try await LocalServer.start { $0.hasNews = false }
    defer { Task { await local.stop() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }

    // The top lists nothing, rather than refusing, as Hotline waits for good on a refusal there.
    #expect(try await admin.client.getNewsCategories().isEmpty)
    let off = "This server's news is off."
    await ServerFilesTests.expect(off) { _ = try await admin.client.getNewsArticles(path: ["General"]) }
    await ServerFilesTests.expect(off) { _ = try await admin.client.getNewsArticle(id: 1, path: ["General"]) }
    await ServerFilesTests.expect(off) { try await admin.client.postNewsArticle(title: "Hi", text: "Hello", path: ["General"]) }
    await ServerFilesTests.expect(off) { try await admin.client.deleteNewsArticle(id: 1, path: ["General"]) }
    await ServerFilesTests.expect(off) { try await admin.client.newNewsFolder(name: "Games") }
    await ServerFilesTests.expect(off) { try await admin.client.newNewsCategory(name: "Chess") }
    await ServerFilesTests.expect(off) { try await admin.client.deleteNewsItem(path: ["General"]) }

    // On again, all of it's there, as it was.
    var configuration = local.configuration
    configuration.hasNews = true
    try await local.server.update(configuration)
    #expect(try await admin.client.getNewsCategories().map(\.name) == ["General"])
    try await admin.client.postNewsArticle(title: "Hi", text: "Hello", path: ["General"])
    #expect(try await admin.client.getNewsArticles(path: ["General"]).map(\.title) == ["Hi"])
  }

  // MARK: - The Host, from the App

  @Test func onlyAdminsStartThreadsWhereTheHostSaysSo() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let server = local.server
    let news = try await server.makeNewsItem(.category, named: "Announcements", in: 0)
    let games = try await server.makeNewsItem(.bundle, named: "Games", in: 0)
    #expect(try await server.setOnlyAdminsStartThreads(true, in: news).onlyAdminsStartThreads)
    #expect(try await local.database.newsItem(id: news.id)?.onlyAdminsStartThreads == true)
    // Only for a topic.
    await #expect(throws: HotlineServer.NewsEditFailure.gone) { try await server.setOnlyAdminsStartThreads(true, in: games) }

    // Admins, who can delete articles, start threads, and everyone else replies, to what's there.
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    await ServerFilesTests.expect("Only admins can start threads in “Announcements”. You can reply to what's there.") {
      try await ada.client.postNewsArticle(title: "Hi", text: "Hello", path: ["Announcements"])
    }
    try await admin.client.postNewsArticle(title: "Welcome", text: "Hello all", path: ["Announcements"])
    try await ada.client.postNewsArticle(title: "Re: Welcome", text: "Thanks", path: ["Announcements"], parentID: 1)
    await ServerFilesTests.expect("The article you're replying to isn't there anymore.") {
      try await ada.client.postNewsArticle(title: "Re: Nothing", text: "Hm", path: ["Announcements"], parentID: 9)
    }
    #expect(try await ada.client.getNewsArticles(path: ["Announcements"]).map(\.title) == ["Welcome", "Re: Welcome"])

    // Switched off, anyone who can post starts them.
    try await server.setOnlyAdminsStartThreads(false, in: news)
    try await ada.client.postNewsArticle(title: "Mine", text: "Hello", path: ["Announcements"])
    #expect(try await local.database.newsArticles(in: news.id).count == 3)
  }

  @Test func theHostArrangesTheNewsAndClientsListItSo() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let server = local.server
    let database = local.database
    func names(in parent: Int64) async throws -> [String] {
      try await database.newsItems(in: parent).map(\.name)
    }

    // Made after what's there, or where it's put.
    let games = try await server.makeNewsItem(.bundle, named: "Games", in: 0)
    let zebra = try await server.makeNewsItem(.category, named: "Zebra", in: 0)
    let welcome = try await server.makeNewsItem(.category, named: "Welcome", in: 0, at: 0)
    #expect(try await names(in: 0) == ["Welcome", "General", "Games", "Zebra"])

    // Moved among what's beside it, and into a category, at a place there, in the order given,
    // or after what's there without one.
    try await server.moveNewsItems([zebra], into: 0, at: 1)
    #expect(try await names(in: 0) == ["Welcome", "Zebra", "General", "Games"])
    let chess = try await server.makeNewsItem(.category, named: "Chess", in: games.id)
    try await server.moveNewsItems([welcome, zebra], into: games.id, at: 0)
    #expect(try await names(in: games.id) == ["Welcome", "Zebra", "Chess"])
    #expect(try await names(in: 0) == ["General", "Games"])
    try await server.moveNewsItems([welcome], into: 0)
    #expect(try await names(in: 0) == ["General", "Games", "Welcome"])
    // Only what's moved somewhere else is noted.
    await server.writeActivity()
    let moves = try await database.activity(of: nil, limit: 50).filter { $0.kind == .newsItemMoved }
    #expect(moves.count == 3)

    // Clients list it as it's arranged.
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    #expect(try await admin.client.getNewsCategories().map(\.name) == ["General", "Games", "Welcome"])
    #expect(try await admin.client.getNewsCategories(path: ["Games"]).map(\.name) == ["Zebra", "Chess"])
    // What a client makes goes after what's there.
    try await admin.client.newNewsFolder(name: "Archive")
    #expect(try await names(in: 0).last == "Archive")

    // Sorted by name, as the Finder sorts names, numbers and all, in any case.
    _ = try await server.makeNewsItem(.category, named: "Topic 10", in: 0)
    _ = try await server.makeNewsItem(.category, named: "topic 9", in: 0)
    try await server.sortNewsItems(in: 0)
    #expect(try await names(in: 0) == ["Archive", "Games", "General", "topic 9", "Topic 10", "Welcome"])
    await #expect(throws: HotlineServer.NewsEditFailure.gone) { try await server.sortNewsItems(in: chess.id) }
  }

  @Test func theHostMakesRenamesMovesAndDeletesWhatsInTheNews() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let server = local.server
    let database = local.database
    typealias Failure = HotlineServer.NewsEditFailure
    func names(in parent: Int64) async throws -> [String] {
      try await database.newsItems(in: parent).map(\.name)
    }

    // Made as anyone's are, tidied, with every rule of 381 and 382.
    let games = try await server.makeNewsItem(.bundle, named: "  Games ", in: 0)
    #expect(games.name == "Games")
    let chess = try await server.makeNewsItem(.category, named: "Chess", in: games.id)
    #expect(try await names(in: games.id) == ["Chess"])
    await #expect(throws: Failure.nameTaken("general")) { try await server.makeNewsItem(.category, named: "general", in: 0) }
    await #expect(throws: Failure.noName) { try await server.makeNewsItem(.category, named: "   ", in: 0) }
    await #expect(throws: Failure.unusableName("ab")) { try await server.makeNewsItem(.category, named: "a\u{7}b", in: 0) }
    await #expect(throws: Failure.unusableName(String(repeating: "x", count: 64))) {
      try await server.makeNewsItem(.category, named: String(repeating: "x", count: 65), in: 0)
    }
    // Only in a category, not a topic.
    await #expect(throws: Failure.gone) { try await server.makeNewsItem(.category, named: "Openings", in: chess.id) }
    // Not one classic Hotline couldn't tell from what's there, as "✓" is "?" in Mac OS Roman.
    _ = try await server.makeNewsItem(.category, named: "Puzzles ?", in: games.id)
    await #expect(throws: Failure.mistakenFor("Puzzles ✓", "Puzzles ?")) { try await server.makeNewsItem(.category, named: "Puzzles ✓", in: games.id) }

    // Renamed, in any case but another's, and as clients then list it.
    let renamed = try await server.renameNewsItem(chess, to: "Chess Club")
    #expect(renamed.name == "Chess Club")
    #expect(try await server.renameNewsItem(renamed, to: "chess club").name == "chess club")
    await #expect(throws: Failure.nameTaken("Puzzles ?")) { try await server.renameNewsItem(renamed, to: "Puzzles ?") }
    await #expect(throws: Failure.mistakenFor("Puzzles ✓", "Puzzles ?")) { try await server.renameNewsItem(renamed, to: "Puzzles ✓") }
    let admin = try await local.connectAsAdmin()
    defer { Task { await admin.disconnect() } }
    #expect(try await admin.client.getNewsCategories(path: ["Games"]).map(\.name) == ["chess club", "Puzzles ?"])

    // Moved with everything in it, to the top, or into a category, but not into a topic, itself,
    // what's in it, or beside something with its name.
    let board = try await server.makeNewsItem(.bundle, named: "Board", in: games.id)
    _ = try await server.makeNewsItem(.category, named: "Go", in: board.id)
    try await server.moveNewsItems([board], into: 0)
    #expect(try await names(in: 0) == ["General", "Games", "Board"])
    #expect(try await names(in: board.id) == ["Go"])
    await #expect(throws: Failure.gone) { try await server.moveNewsItems([games], into: chess.id) }
    await #expect(throws: Failure.intoItself) { try await server.moveNewsItems([games], into: games.id) }
    let deep = try await server.makeNewsItem(.bundle, named: "Deep", in: games.id)
    await #expect(throws: Failure.intoItself) { try await server.moveNewsItems([games], into: deep.id) }
    let general = try #require(try await database.newsItems(in: 0).first { $0.name == "General" })
    _ = try await server.makeNewsItem(.category, named: "General", in: board.id)
    await #expect(throws: Failure.nameTaken("General")) { try await server.moveNewsItems([general], into: board.id) }
    #expect(try await names(in: 0) == ["General", "Games", "Board"])

    // No deeper than news goes: eight levels, counting the topic at the bottom. Board and its
    // topic take two, so they fit in the sixth level down, and not the seventh.
    var levels: [Int64] = []
    for level in 1...7 {
      levels.append(try await server.makeNewsItem(.bundle, named: "Level \(level)", in: levels.last ?? 0).id)
    }
    await #expect(throws: Failure.tooDeep) { try await server.moveNewsItems([board], into: levels[6]) }
    try await server.moveNewsItems([board], into: levels[5])
    #expect(try await database.newsPath(of: board.id)?.count == 7)
    try await server.moveNewsItems([board], into: levels[1])
    #expect(try await database.newsPath(of: board.id) == ["Level 1", "Level 2", "Board"])

    // Deleted with everything in it, and an article with its replies.
    try await admin.client.postNewsArticle(title: "Opening", text: "e4", path: ["Games", "chess club"])
    try await admin.client.postNewsArticle(title: "Re: Opening", text: "e5", path: ["Games", "chess club"], parentID: 1)
    try await admin.client.postNewsArticle(title: "Endgame", text: "Kd6", path: ["Games", "chess club"])
    try await server.deleteNewsArticles([(chess.id, 1), (chess.id, 2)])
    #expect(try await database.newsArticles(in: chess.id).map(\.titleText) == ["Endgame"])
    // Deep's in Games, so it's gone by the time it's reached.
    try await server.deleteNewsItems([games, deep])
    #expect(try await names(in: 0) == ["General", "Level 1"])
    #expect(try await database.newsItem(id: chess.id) == nil)

    // All of it as yours, in Activity.
    await server.writeActivity()
    let lines = try await database.activity(of: nil, limit: 100).filter { $0.actor == HotlineServerVisitor.host }.map { HostActivityText.line(for: $0, shownFor: nil) }
    let titles = lines.map(\.title)
    #expect(titles.contains("You made the category “Games”"))
    #expect(titles.contains("You renamed the topic “Chess” to “Chess Club”"))
    #expect(titles.contains("You moved the category “Board” to the top of News"))
    #expect(titles.contains("You moved the category “Board” into “Level 1/Level 2”"))
    #expect(titles.filter { $0 == "You deleted the category “Deep”" }.isEmpty)
    #expect(titles.contains("You deleted the article “Opening”"))
    #expect(titles.contains("You deleted the category “Games”"))
    #expect(lines.first { $0.title == "You moved the category “Board” to the top of News" }?.subtitle == "From “Games”")
    #expect(lines.first { $0.title == "You renamed the topic “Chess” to “Chess Club”" }?.subtitle == "In “Games”")
  }

  // MARK: -

  /// A news path, as clients send one.
  static func path(_ components: [String]) -> [UInt8] {
    var bytes: [UInt8] = [UInt8(components.count >> 8), UInt8(components.count & 0xFF)]
    for component in components {
      let name = Array(component.utf8)
      bytes += [0, 0, UInt8(name.count)] + name
    }
    return bytes
  }

  /// An article, as a classic client asks for one.
  static func article(_ number: UInt32, in path: [String], by client: RawClient) async throws -> HotlineTransaction {
    var request = await client.transaction(.getNewsArticleData)
    request.fields.append(RawClient.field(.newsPath, Self.path(path)))
    request.fields.append(RawClient.field(.newsArticleID, [UInt8(number >> 24), UInt8(number >> 16 & 0xFF), UInt8(number >> 8 & 0xFF), UInt8(number & 0xFF)]))
    request.fields.append(RawClient.field(.newsArticleDataFlavor, Array("text/plain".utf8)))
    return try await client.request(request)
  }

  /// An article's neighbors: before, after, what it replies to, and its first reply.
  static func links(of reply: HotlineTransaction) -> [Int] {
    [.newsArticlePrevious, .newsArticleNext, .newsArticleParentArticle, .newsArticleFirstChildArticle].map {
      reply.getField(type: $0)?.getInteger() ?? -1
    }
  }
}
