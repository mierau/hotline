import AppKit
import Foundation
import Testing
@testable import Hotline

/// The News page in Settings: how much there is, as its row says, and taking posts off the board,
/// one at a time or all at once, as the host can and nothing else can.
@MainActor
struct HostNewsTests {
  @Test func theSummarySaysHowMuchThereIsAndPostsCanBeTakenOff() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }

    await host.countNews()
    #expect(host.boardSummary == "No posts yet")
    #expect(host.newsSummary == "1 topic, no articles")
    let server = try await host.prepare()
    for text in ["First", "Second", "Third"] {
      _ = try await server.database.addBoardPost(name: "Ada", login: nil, address: nil, said: HotlineServerText.Said(text))
    }
    await host.countNews()
    #expect(host.boardSummary == "3 posts")

    let posts = await host.boardPosts(limit: 2)
    #expect(posts.map(\.text) == ["Third", "Second"])
    let version = host.activityVersion
    try await host.deleteBoardPost(try #require(posts.last))
    #expect(host.boardSummary == "2 posts")
    #expect(host.activityVersion != version)
    try await host.clearBoard()
    #expect(host.boardSummary == "No posts yet")
    host.update { $0.hasMessageBoard = false }
    #expect(host.boardSummary == "Off")
    host.update { $0.hasNews = false }
    #expect(host.newsSummary == "Off")
    host.update { $0.hasNews = true }
    #expect(host.newsSummary == "1 topic, no articles")

    let activity = try await server.database.activity(of: nil, limit: 10)
    #expect(activity.contains { $0.kind == .boardPostDeleted && $0.parts == ["Ada", "Second"] })
    #expect(activity.contains { $0.kind == .boardCleared && $0.count == 2 })
    await host.closeForTesting()
  }

  @Test func theBoardPageSavesAPostAsItsWrittenAndReadsAPageAtATime() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    let server = try await host.prepare()
    for text in ["First", "Second", "Third"] {
      _ = try await server.database.addBoardPost(name: "Ada", login: nil, address: nil, said: HotlineServerText.Said(text))
    }

    // Read a page at a time, the newest first.
    let posts = await host.boardPosts(limit: 2)
    #expect(posts.map(\.text) == ["Third", "Second"])
    #expect(await host.boardPosts(limit: 2, before: posts.last?.id).map(\.text) == ["First"])

    // Saved as it's written, over and over, it's one change in the activity, saying what it says now.
    let version = host.activityVersion
    _ = try await host.editBoardPost(posts[0], text: "Third, fix")
    let saved = try #require(try await host.editBoardPost(posts[0], text: "Third, fixed"))
    #expect(saved.text == "Third, fixed")
    #expect(saved.id == posts[0].id)
    #expect(host.activityVersion != version)
    try await host.deleteBoardPost(posts[1])
    #expect(await host.boardPosts(limit: 10).map(\.text) == ["Third, fixed", "First"])
    await host.countNews()
    #expect(host.boardSummary == "2 posts")
    await #expect(throws: HotlineServer.BoardEditFailure.empty) {
      _ = try await host.editBoardPost(saved, text: " ")
    }

    // Banning whoever posted from elsewhere takes all of theirs off; this Mac's can't be banned.
    let spam = try await server.database.addBoardPost(name: "Spammer", login: nil, address: "203.0.113.9", said: HotlineServerText.Said("Buy now"))
    _ = try await server.database.addBoardPost(name: "Spammer", login: nil, address: "203.0.113.9", said: HotlineServerText.Said("Buy again"))
    let mine = try await server.database.addBoardPost(name: "Host", login: nil, address: "127.0.0.1", said: HotlineServerText.Said("Welcome"))
    #expect(!mine.canBeBanned)
    try await host.banPoster(of: spam, for: nil)
    #expect(await host.boardPosts(limit: 10).map(\.text) == ["Welcome", "Third, fixed", "First"])
    #expect(try await server.database.bans().contains { $0.address == "203.0.113.9" })

    let activity = try await server.database.activity(of: nil, limit: 10)
    let edits = activity.filter { $0.kind == .boardPostEdited }
    #expect(edits.count == 1)
    #expect(edits.first?.parts == ["Ada", "Third, fixed"])
    #expect(edits.first?.count == 2)
    #expect(activity.contains { $0.kind == .boardPostDeleted && $0.parts == ["Ada", "Second"] })
    await host.closeForTesting()
  }

  @Test func aNewPostIsShownOnceThoughTwoReadsFindIt() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    let server = try await host.prepare()

    // The first post on an empty board, found by two reads at once, as posting and the page's
    // own reading do: the second has nothing to put in.
    let first = try await server.database.addBoardPost(name: "Ada", login: nil, address: nil, said: HotlineServerText.Said("First"))
    let page = await host.boardPosts(limit: 10)
    var shown: [HostBoardDraft] = []
    for _ in 0..<2 {
      shown.insert(contentsOf: HostBoardDraft.newer(in: page, than: shown).map(HostBoardDraft.init), at: 0)
    }
    #expect(shown.map(\.id) == [first.id])

    // Only what's newer goes on top.
    let second = try await server.database.addBoardPost(name: "Bea", login: nil, address: nil, said: HotlineServerText.Said("Second"))
    #expect(HostBoardDraft.newer(in: await host.boardPosts(limit: 10), than: shown).map(\.id) == [second.id])
    await host.closeForTesting()
  }

  @Test func guestsRowsSayWhatGuestsCanDoOnEachPage() {
    let read: HotlineUserAccessOptions = .canReadMessageBoard
    let post: HotlineUserAccessOptions = .canPostMessageBoard
    #expect(HostGuestAccess.board([read, post]) == "Can read and post to the board")
    #expect(HostGuestAccess.board(read) == "Can read the board, but not post")
    #expect(HostGuestAccess.board(post) == "Can post to the board, but not read it")
    #expect(HostGuestAccess.board([]) == "Can't read or post to the board")

    // News has the same two permissions, said the same way, and says what more there is to do.
    #expect(HostGuestAccess.news([read, post]) == "Can read and post articles")
    #expect(HostGuestAccess.news(read) == "Can read articles, but not post")
    #expect(HostGuestAccess.news(post) == "Can post articles, but not read them")
    #expect(HostGuestAccess.news([]) == "Can't read or post articles")
    #expect(HostGuestAccess.news([read, post, .canDeleteNewsArticles]) == "Can read, post and delete articles")
    #expect(HostGuestAccess.news([read, post, .canDeleteNewsArticles, .canCreateNewsFolders]) == "Can read, post and delete articles, and make and delete topics")
    #expect(HostGuestAccess.news([read, .canDeleteNewsArticles]) == "Can read and delete articles, but not post")
    #expect(HostGuestAccess.news(.canDeleteNewsArticles) == "Can delete articles, but not read or post them")
    #expect(HostGuestAccess.news(.canCreateNewsCategories) == "Can make and delete topics, but not read or post articles")

    // Files, the same way, of downloading and uploading.
    #expect(HostGuestAccess.files([.canDownloadFiles, .canUploadFiles]) == "Can download files and upload to upload folders")
    #expect(HostGuestAccess.files([.canDownloadFiles, .canUploadAnywhere]) == "Can download files and upload anywhere")
    #expect(HostGuestAccess.files(.canDownloadFiles) == "Can download files, but not upload")
    #expect(HostGuestAccess.files(.canUploadFiles) == "Can upload to upload folders, but not download")
    #expect(HostGuestAccess.files([]) == "Can browse files, but not download or upload")
    #expect(HostGuestAccess.files([.canDownloadFiles, .canDeleteFiles]) == "Can download and delete files, but not upload")
    #expect(HostGuestAccess.files([.canDownloadFiles, .canRenameFiles, .canMoveFolders, .canDeleteFiles, .canUploadAnywhere, .canViewDropBoxes]) == "Can download, rename, move and delete files, upload anywhere and see inside drop boxes")
    #expect(HostGuestAccess.files(.canViewDropBoxes) == "Can see inside drop boxes, but not download or upload")
  }

  @Test func theHostPostsToTheBoardAsTheirServer() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.name = "Rusty Modem"
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    let server = try await host.prepare()

    // With no name typed, it's the server's.
    let version = host.activityVersion
    try await host.postToBoard("Welcome, everyone.", as: "")
    let posts = await host.boardPosts(limit: 10)
    #expect(posts.map(\.name) == ["Rusty Modem"])
    #expect(posts.map(\.text) == ["Welcome, everyone."])
    #expect(host.boardSummary == "1 post")
    #expect(host.activityVersion != version)
    #expect(host.boardPostName == "")
    await #expect(throws: HotlineServer.BoardEditFailure.empty) {
      try await host.postToBoard(" \n ", as: "Sysop")
    }
    // Not posted, the name isn't kept.
    #expect(host.boardPostName == "")

    // Another name, typed, is what it's from, and kept for the next.
    try await host.postToBoard("Back at nine.", as: " Sysop ")
    #expect(await host.boardPosts(limit: 1).first?.name == "Sysop")
    #expect(host.boardPostName == "Sysop")
    // The server's own, typed, is kept as the server's, so it follows the server's as it's renamed.
    try await host.postToBoard("Hi", as: "Rusty Modem")
    #expect(host.boardPostName == "")
    // A blank name is the server's own.
    #expect(try await server.postToBoard("Hi again", as: "  ").name == "Rusty Modem")
    await host.closeForTesting()
  }

  @Test func aFeedTypedInItsRowIsOnlyKeptOnceItWorks() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    let server = try await host.prepare()
    let feeds = FeedServer { request in
      request.url?.host() == "blog.example.com"
        ? HotlineServerFeedResponse(status: 200, body: ServerFeedsTests.rss([("r1", "One", 1)]))
        : HotlineServerFeedResponse(status: 404)
    }
    await server.setFeedFetch { try await feeds.fetch($0) }
    let general = try #require(await host.newsItems(in: 0).first { $0.name == "General" })
    let drafts = HostNewsFeedDrafts()

    // One row to type in at a time, while it's empty, which goes as it's left empty.
    let empty = drafts.start()
    #expect(drafts.start() == empty)
    #expect(await drafts.add(empty, to: general, host: host, again: false) == nil)
    #expect(drafts.drafts.isEmpty)

    // One that doesn't work says why, and isn't added, nor tried again as it's left, unchanged,
    // but is with Return.
    let row = drafts.start()
    drafts.type("gone.example.com", in: row)
    #expect(await drafts.add(row, to: general, host: host) == nil)
    #expect(drafts.drafts.map(\.problem) == [HotlineServerFeedFailure.status(404).errorDescription])
    #expect(await host.newsFeeds(for: general.id).isEmpty)
    #expect(await drafts.add(row, to: general, host: host, again: false) == nil)
    #expect(await feeds.requests.count == 1)
    #expect(await drafts.add(row, to: general, host: host, again: true) == nil)
    #expect(await feeds.requests.count == 2)

    // Changed, what was wrong goes, and one that works takes the row's place, as it's left.
    drafts.type("blog.example.com", in: row)
    #expect(drafts.drafts.map(\.problem) == [nil])
    let feed = try #require(await drafts.add(row, to: general, host: host, again: false))
    #expect(feed.url.absoluteString == "https://blog.example.com")
    #expect(drafts.drafts.isEmpty)
    #expect(await host.newsFeeds(for: general.id).map(\.id) == [feed.id])

    // Feeds switched off, the rows being added go, with nothing to ask about.
    drafts.type("half typed", in: drafts.start())
    drafts.removeAll()
    #expect(drafts.drafts.isEmpty)
    await host.closeForTesting()
  }

  @Test func whatsDroppedGoesBesideOrIntoWhereItsDropped() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    let server = try await host.prepare()
    let games = try await host.makeNewsItem(.bundle, named: "Games", in: 0)
    let chess = try await host.makeNewsItem(.category, named: "Chess", in: games.id)
    let go = try await host.makeNewsItem(.category, named: "Go", in: games.id)
    let zebra = try await host.makeNewsItem(.category, named: "Zebra", in: 0)
    _ = try await server.database.postNewsArticle(
      in: chess.id, replyingTo: 0, title: HotlineServerText.Said("Openings"), poster: "Ada",
      login: nil, address: nil, flags: 0, body: HotlineServerText.Said("e4")
    )
    let browser = HostNewsBrowser()
    await browser.reload(host)
    let general = try #require(browser.rows.first { $0.item?.name == "General" }?.item)
    // Where it goes, as "category:place", "end" for after everything, or nil where it can't.
    func dropping(_ moving: [HotlineServerNewsItem], _ place: HostNewsDropPlace, on item: HotlineServerNewsItem) throws -> String? {
      let row = try #require(browser.row(HostNewsRow.itemID(item.id)))
      return browser.destination(of: moving, dropped: place, on: row).map { "\($0.parent):\($0.index.map(String.init) ?? "end")" }
    }

    // Beside a row, at its place among what's staying.
    #expect(try dropping([zebra], .before, on: general) == "0:0")
    #expect(try dropping([zebra], .after, on: general) == "0:1")
    #expect(try dropping([general], .after, on: zebra) == "0:2")
    #expect(try dropping([zebra], .after, on: games) == "0:2")
    // Into a category, after what's in it, but not into itself or what's in it.
    #expect(try dropping([zebra], .into, on: games) == "\(games.id):end")
    #expect(try dropping([games], .into, on: games) == nil)
    #expect(browser.endIndex(in: 0, moving: [zebra]) == 2)

    // Just under an open category, first in it, and beside what's in it.
    await browser.toggle(try #require(browser.row(HostNewsRow.itemID(games.id))), host: host)
    #expect(try dropping([zebra], .after, on: games) == "\(games.id):0")
    #expect(try dropping([zebra], .before, on: chess) == "\(games.id):0")
    #expect(try dropping([zebra], .after, on: go) == "\(games.id):2")
    #expect(try dropping([games], .before, on: chess) == nil)
    // On an article, after its topic.
    await browser.toggle(try #require(browser.row(HostNewsRow.itemID(chess.id))), host: host)
    let article = try #require(browser.rows.first { $0.article != nil })
    #expect(browser.destination(of: [zebra], dropped: .before, on: article).map { "\($0.parent):\($0.index ?? -1)" } == "\(games.id):1")

    // Something made goes in a selected category, after what's in it, or just after a topic.
    #expect(browser.newPlace(in: [HostNewsRow.itemID(games.id)]) == (games.id, nil))
    #expect(browser.newPlace(in: [HostNewsRow.itemID(chess.id)]) == (games.id, 1))
    #expect(browser.newPlace(in: [article.id]) == (games.id, 1))
    #expect(browser.newPlace(in: []) == (0, nil))
    await host.closeForTesting()
  }

  @Test func aDragGoesByTheRowItsOverAndShowsWhereItllGoBetweenThem() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    let server = try await host.prepare()
    let games = try await host.makeNewsItem(.bundle, named: "Games", in: 0)
    let chess = try await host.makeNewsItem(.category, named: "Chess", in: games.id)
    _ = try await host.makeNewsItem(.category, named: "Go", in: games.id)
    let zebra = try await host.makeNewsItem(.category, named: "Zebra", in: 0)
    _ = try await server.database.postNewsArticle(
      in: chess.id, replyingTo: 0, title: HotlineServerText.Said("Openings"), poster: "Ada",
      login: nil, address: nil, flags: 0, body: HotlineServerText.Said("e4")
    )
    let browser = HostNewsBrowser()
    await browser.reload(host)
    await browser.toggle(try #require(browser.row(HostNewsRow.itemID(games.id))), host: host)
    await browser.toggle(try #require(browser.row(HostNewsRow.itemID(chess.id))), host: host)
    #expect(browser.rows.map { $0.item?.name ?? $0.article?.article.titleText ?? "?" } == ["General", "Games", "Chess", "Openings", "Go", "Zebra"])
    // Shown 20 tall, 28 apart, so each row's edges are halfway across the 8 between them: from 96,
    // 28 at a time, to 264.
    for (index, row) in browser.rows.enumerated() {
      browser.frames[row.id] = CGRect(x: 20, y: 100 + 28 * CGFloat(index), width: 380, height: 20)
    }
    func place(_ y: CGFloat) -> String {
      let (row, place) = browser.dropPlace(at: CGPoint(x: 100, y: y))
      return "\(row.map { $0.item?.name ?? $0.article?.article.titleText ?? "?" } ?? "end") \(place)"
    }

    // Each row's top half is before it, and its bottom half after, with a category's middle half
    // into it, the space between two going to the nearer, and below them all, after everything.
    #expect(place(50) == "General before")
    #expect(place(109) == "General before")
    #expect(place(111) == "General after")
    #expect(place(122) == "General after")
    #expect(place(126) == "Games before")
    #expect(place(138) == "Games into")
    #expect(place(150) == "Games after")
    #expect(place(190) == "Openings before")
    #expect(place(300) == "end after")
    #expect((96..<264).allSatisfy { browser.dropPlace(at: CGPoint(x: 100, y: CGFloat($0))).row != nil })

    // A line, where it'll go, from where its icon will start, 15 further in for each level from
    // the rows' 20: after one row and before the next, the same line, between them.
    func mark(_ y: CGFloat, moving: [HotlineServerNewsItem] = [zebra]) -> HostNewsDropTarget.Mark? {
      browser.dragOver(CGPoint(x: 100, y: y), moving: moving)
      return browser.drop?.mark
    }
    #expect(mark(111) == .line(y: 124, x: 35))
    #expect(mark(126) == .line(y: 124, x: 35))
    // Under an open category, first in it.
    #expect(mark(150) == .line(y: 152, x: 50))
    // After an open topic, under its articles, and by an article, after its topic too.
    #expect(mark(170) == .line(y: 208, x: 50))
    #expect(mark(190) == .line(y: 208, x: 50))
    // After the last thing in a category, in it, and before what's after the category, out of it.
    #expect(mark(230) == .line(y: 236, x: 50))
    #expect(mark(240) == .line(y: 236, x: 35))
    // Below everything, after it, at the top.
    #expect(mark(300) == .line(y: 264, x: 35))
    // Into a category, it lights up, but not into itself.
    #expect(mark(138) == .row(top: 124, bottom: 152))
    #expect(mark(138, moving: [games]) == nil)
    #expect(browser.drop == nil)
    browser.dragOver(CGPoint(x: 100, y: 111), moving: [zebra])
    browser.dragEnded()
    #expect(browser.drop == nil)
    await host.closeForTesting()
  }

  @Test func aPressIsHeldUntilItsAClickAndAClickOnWhatsSelectedsNameRenamesIt() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    let server = try await host.prepare()
    let games = try await host.makeNewsItem(.bundle, named: "Games", in: 0)
    let chess = try await host.makeNewsItem(.category, named: "Chess", in: games.id)
    _ = try await host.makeNewsItem(.category, named: "Go", in: games.id)
    _ = try await host.makeNewsItem(.category, named: "Zebra", in: 0)
    _ = try await server.database.postNewsArticle(
      in: chess.id, replyingTo: 0, title: HotlineServerText.Said("Openings"), poster: "Ada",
      login: nil, address: nil, flags: 0, body: HotlineServerText.Said("e4")
    )
    let browser = HostNewsBrowser()
    await browser.reload(host)
    await browser.toggle(try #require(browser.row(HostNewsRow.itemID(games.id))), host: host)
    await browser.toggle(try #require(browser.row(HostNewsRow.itemID(chess.id))), host: host)
    // General, Games, Chess, Openings, Go and Zebra, 20 tall and 28 apart from 100, each name 60
    // wide past its icon, and Games's arrow at its left.
    for (index, row) in browser.rows.enumerated() {
      let top = 100 + 28 * CGFloat(index)
      browser.frames[row.id] = CGRect(x: 20, y: top, width: 380, height: 20)
      if row.item != nil {
        browser.nameFrames[row.id] = CGRect(x: 20 + CGFloat(row.depth + 1) * 15 + 22, y: top + 2, width: 60, height: 16)
      }
    }
    let rows = browser.rows
    browser.arrowFrames[rows[1].id] = CGRect(x: 20, y: 131, width: 10, height: 14)
    // A press goes with the row it's on, reaching halfway to the next, but not on an arrow, or below
    // them all.
    #expect(browser.row(at: CGPoint(x: 100, y: 122))?.id == rows[0].id)
    #expect(browser.row(at: CGPoint(x: 100, y: 126))?.id == rows[1].id)
    #expect(browser.row(at: CGPoint(x: 25, y: 138)) == nil)
    #expect(browser.row(at: CGPoint(x: 100, y: 300)) == nil)

    let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 500, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let dragOut = HostNewsDragOut()
    dragOut.doubleClickInterval = 0.2
    var selection: Set<String> = []
    var renamed: [String] = []
    var renaming: String?
    dragOut.browser = browser
    dragOut.selection = { selection }
    dragOut.select = { selection = $0 }
    dragOut.isRenaming = { renaming == $0 }
    dragOut.rename = { renamed.append($0) }
    let anchor = HostNewsDragAnchorView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
    anchor.owner = dragOut
    dragOut.anchor = anchor
    dragOut.anchorFrame = CGRect(x: 0, y: 0, width: 500, height: 400)
    window.contentView?.addSubview(anchor)
    window.orderFrontRegardless()
    // A press at a point in the list, from the top, as the rows are, with its release waiting, so
    // one that's held is a click. True when it's held.
    func press(_ point: CGPoint, count: Int = 1, flags: NSEvent.ModifierFlags = []) throws -> Bool {
      let location = NSPoint(x: point.x, y: 400 - point.y)
      func event(_ type: NSEvent.EventType) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
          with: type, location: location, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1
        ))
      }
      NSApp.postEvent(try event(.leftMouseUp), atStart: false)
      return dragOut.press(try event(.leftMouseDown))
    }
    // Long enough for a rename to start, and for the press put back to go by.
    func settle() async throws {
      try await Task.sleep(for: .milliseconds(400))
    }
    // Long enough for the press put back to go to the list, as it does before another comes.
    func replayed() async throws {
      try await Task.sleep(for: .milliseconds(40))
    }
    let generalName = CGPoint(x: 70, y: 110)

    // A press on a row is held, and selects it at once, but doesn't rename what wasn't selected.
    #expect(try press(generalName))
    #expect(selection == [rows[0].id])
    try await settle()
    #expect(renamed.isEmpty)
    // A click on the name of what's all that's selected renames it, a moment later.
    #expect(try press(generalName))
    try await settle()
    #expect(renamed == [rows[0].id])
    // Not beside its name, nor the first click of a double click, which goes to the list.
    #expect(try press(CGPoint(x: 300, y: 110)))
    try await settle()
    #expect(try press(generalName))
    try await replayed()
    #expect(try !press(generalName, count: 2))
    try await settle()
    #expect(renamed == [rows[0].id])
    // Presses on an arrow, with a key held, on an article, on a name being renamed, or below the rows
    // go to the list as they are.
    #expect(try !press(CGPoint(x: 25, y: 138)))
    #expect(try !press(CGPoint(x: 100, y: 250), flags: .command))
    #expect(try !press(CGPoint(x: 100, y: 194)))
    renaming = rows[0].id
    #expect(try !press(generalName))
    renaming = nil
    #expect(try !press(CGPoint(x: 100, y: 300)))
    #expect(selection == [rows[0].id])
    // The space between rows is the nearer one's.
    #expect(try press(CGPoint(x: 300, y: 125)))
    #expect(selection == [rows[1].id])
    try await settle()
    #expect(renamed == [rows[0].id])
    await host.closeForTesting()
  }

  @Test func theNewsPageBrowsesAndTidiesNewsWhileTheServerIsOff() async throws {
    let url = FileManager.default.temporaryDirectory.appending(component: "Hotline News Test \(UUID())")
    let label = "Hotline News Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: url)
    }
    let host = ServerHost(folder: HotlineServerFolder(url: url), keychainLabel: label, affectsThisMac: false)
    host.update {
      $0.reach = .thisMac
      $0.advertisesOnNetwork = false
      $0.port = UInt16.random(in: 20_000...45_000)
      $0.encryption.port = $0.port + 2
    }
    let server = try await host.prepare()
    #expect(!host.isRunning)

    // Made while it's off, as yours.
    let version = host.activityVersion
    let games = try await host.makeNewsItem(.bundle, named: "Games", in: 0)
    let chess = try await host.makeNewsItem(.category, named: "Chess", in: games.id)
    #expect(host.activityVersion != version)
    #expect(host.newsSummary == "2 topics, no articles")
    for (number, parent) in [(1, 0), (2, 1), (3, 0), (4, 2)] {
      _ = try await server.database.postNewsArticle(
        in: chess.id, replyingTo: Int64(parent), title: HotlineServerText.Said("Move \(number)"), poster: "Ada",
        login: nil, address: nil, flags: 0, body: HotlineServerText.Said("e\(number)")
      )
    }

    // A level at a time, as each opens: the top, in the order it's arranged, then what's in
    // Games, then Chess's threads, newest first, each with its replies under it once it's open.
    let browser = HostNewsBrowser()
    await browser.reload(host)
    func shown() -> [String] {
      browser.rows.map { row in
        String(repeating: "  ", count: row.depth) + (row.item?.name ?? row.article?.article.titleText ?? "?")
      }
    }
    #expect(shown() == ["General", "Games"])
    await browser.toggle(try #require(browser.row(HostNewsRow.itemID(games.id))), host: host)
    #expect(shown() == ["General", "Games", "  Chess"])
    await browser.toggle(try #require(browser.row(HostNewsRow.itemID(chess.id))), host: host)
    #expect(shown() == ["General", "Games", "  Chess", "    Move 3", "    Move 1"])
    let first = try #require(browser.rows.first { $0.article?.article.number == 1 })
    #expect(first.opens)
    await browser.toggle(first, host: host)
    #expect(shown() == ["General", "Games", "  Chess", "    Move 3", "    Move 1", "      Move 2"])
    await browser.toggle(try #require(browser.rows.first { $0.article?.article.number == 2 }), host: host)
    #expect(shown().suffix(2) == ["      Move 2", "        Move 4"])

    // Every category, for Move To, and what's in what.
    #expect(browser.categories.map(\.path) == [["Games"]])
    #expect(browser.category(games.id, isWithin: games))
    #expect(!browser.category(games.id, isWithin: chess))
    // Something made goes in the category that's selected, or beside what is.
    #expect(browser.placeForNew(in: [HostNewsRow.itemID(games.id)]) == games.id)
    #expect(browser.placeForNew(in: [HostNewsRow.itemID(chess.id)]) == games.id)
    #expect(browser.placeForNew(in: [first.id]) == games.id)
    #expect(browser.placeForNew(in: []) == 0)

    // What's open stays open as it's renamed, and moved.
    let renamed = try await host.renameNewsItem(chess, to: "Chess Club")
    await browser.reload(host)
    #expect(shown().prefix(4) == ["General", "Games", "  Chess Club", "    Move 3"])
    try await host.moveNewsItems([renamed], into: 0)
    await browser.reload(host)
    #expect(shown().prefix(4) == ["General", "Games", "Chess Club", "  Move 3"])
    #expect(browser.rows.first { $0.item?.id == games.id }?.opens == false)

    // An article goes with its replies, and a category with what's in it.
    try await host.deleteNewsArticles([(renamed.id, 1)])
    await browser.reload(host)
    #expect(shown() == ["General", "Games", "Chess Club", "  Move 3"])
    try await host.deleteNewsItems([games])
    await browser.reload(host)
    #expect(shown() == ["General", "Chess Club", "  Move 3"])
    #expect(browser.categories.isEmpty)

    // A topic's feeds, added and checked while it's off, as a test's server fetches them.
    await server.setFeedFetch { _ in HotlineServerFeedResponse(status: 200, body: ServerFeedsTests.rss([("r1", "One", 1)])) }
    let general = try #require(browser.rows.first { $0.item?.name == "General" }?.item)
    await #expect(throws: HotlineServerFeedFailure.unusableAddress) {
      try await host.addNewsFeed("ftp://feeds.example.com", to: general)
    }
    let feed = try await host.addNewsFeed("https://example.com/feed.xml", to: general)
    #expect(feed.title == "Releases Feed")
    #expect(try await host.checkNewsFeed(feed) == 0)
    #expect(await host.newsFeeds(for: general.id).map(\.title) == ["Releases Feed"])
    await browser.reload(host)
    #expect(browser.rows.first { $0.item?.name == "General" }?.item?.feeds == 1)
    #expect(browser.feedProblems.isEmpty)
    // One that couldn't be checked is said on its topic's row, by its name.
    await server.setFeedFetch { _ in HotlineServerFeedResponse(status: 404) }
    await #expect(throws: HotlineServerFeedFailure.status(404)) { try await host.checkNewsFeeds(in: general.id) }
    await browser.reload(host)
    #expect(browser.feedProblems[general.id]?.hasPrefix("Releases Feed: ") == true)
    try await host.removeNewsFeed(feed)
    #expect(await host.newsFeeds(for: general.id).isEmpty)
    await host.closeForTesting()
  }
}
