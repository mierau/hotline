import Foundation
import Testing
@testable import Hotline

/// Topics whose articles come from RSS or Atom feeds: what's read from a feed, and how, what goes
/// into its topic, once, and that people there only reply. No test reaches a real feed: each
/// answers for one with a `FeedServer`.
@MainActor
struct ServerFeedsTests {
  // MARK: - Reading

  @Test func rssIsReadIntoArticlesWithTheirLinks() throws {
    let feed = try HotlineServerFeeds.read(Data(Self.rssSample.utf8))
    #expect(feed.title == "Rusty Releases")
    #expect(feed.entries.count == 3)
    let newest = try #require(feed.entries.first)
    // The entry's own title, not Media RSS's.
    #expect(newest.title == "Version 2.0")
    #expect(newest.guid == "release-2.0")
    #expect(newest.author == "Ada")
    #expect(newest.date == Self.date("2026-11-25T10:00:00Z"))
    #expect(newest.enclosure == "https://example.com/2.0.zip")

    let now = try #require(Self.date("2026-12-01T00:00:00Z"))
    let url = try #require(URL(string: "https://example.com/feed.xml"))
    let poster = HotlineServerFeeds.poster(of: feed, at: url)
    let article = HotlineServerFeeds.article(from: newest, poster: poster, at: url, now: now)
    #expect(article.title == "Version 2.0")
    #expect(article.poster == "Ada")
    // Its full text, rather than its summary, then its link and its enclosure's.
    #expect(article.text == "Faster & smaller.\n\nhttps://example.com/2.0\nhttps://example.com/2.0.zip")
    let older = HotlineServerFeeds.article(from: feed.entries[1], poster: poster, at: url, now: now)
    // RSS's author is an address, with the name after it.
    #expect(older.poster == "Bea")
    #expect(older.posted == Self.date("2026-11-24T10:00:00Z"))
    #expect(older.text == "First one.\n\nhttps://example.com/1.0")

    // Known by its GUID, else its link, and one with neither is known by nothing.
    #expect(HotlineServerFeeds.identity(of: newest, at: url) != nil)
    #expect(HotlineServerFeeds.identity(of: feed.entries[1], at: url) != HotlineServerFeeds.identity(of: newest, at: url))
    #expect(HotlineServerFeeds.identity(of: feed.entries[2], at: url) == nil)
    // The same entry from another feed is another.
    let elsewhere = try #require(URL(string: "https://example.org/feed.xml"))
    #expect(HotlineServerFeeds.identity(of: newest, at: elsewhere) != HotlineServerFeeds.identity(of: newest, at: url))

    // Not all dated, they're the other way around, as the feed lists its newest first.
    #expect(HotlineServerFeeds.oldestFirst(feed.entries).map(\.title) == ["No way to know it", "Version 1.0", "Version 2.0"])
    // A date to come is now.
    let early = try #require(Self.date("2026-11-01T00:00:00Z"))
    #expect(HotlineServerFeeds.article(from: newest, poster: poster, at: url, now: early).posted == early)
  }

  @Test func atomIsReadWithItsXHTMLAndAuthor() throws {
    let feed = try HotlineServerFeeds.read(Data(Self.atomSample.utf8))
    #expect(feed.title == "Mobius Releases")
    #expect(feed.author == "Jeff")
    let url = try #require(URL(string: "https://github.com/jhalter/mobius/releases.atom"))
    let now = try #require(Self.date("2026-12-01T00:00:00Z"))
    let first = try #require(feed.entries.first)
    // When it was published, over when it was updated.
    #expect(first.date == Self.date("2026-11-19T12:00:00.123Z"))
    let poster = HotlineServerFeeds.poster(of: feed, at: url)
    #expect(poster == "Jeff")
    let article = HotlineServerFeeds.article(from: first, poster: poster, at: url, now: now)
    #expect(article.title == "v0.25 <beta>")
    #expect(article.poster == "Jeff")
    #expect(article.text == "Feeds & more.\n\n- One\n\n[Read](https://example.com/x)\n\nhttps://github.com/jhalter/mobius/releases/tag/v0.25\nhttps://example.com/mobius.tgz")
    // Text that says it's text is kept as it is.
    let plain = HotlineServerFeeds.article(from: feed.entries[1], poster: poster, at: url, now: now)
    #expect(plain.text == "5 < 6 and <b> stays")
    #expect(plain.posted == Self.date("2026-11-21T11:00:00Z"))
    // All dated, they're by date.
    #expect(HotlineServerFeeds.oldestFirst(feed.entries).map(\.title) == ["v0.25 &lt;beta&gt;", "Plain"])
  }

  @Test func rss1IsReadByWhatItsAbout() throws {
    let feed = try HotlineServerFeeds.read(Data(Self.rdfSample.utf8))
    #expect(feed.title == "Old School")
    let entry = try #require(feed.entries.first)
    #expect(entry.about == "https://example.com/a")
    #expect(entry.author == "Cat")
    #expect(entry.date == Self.date("2026-11-01T00:00:00Z"))
    let url = try #require(URL(string: "https://example.com/index.rdf"))
    #expect(HotlineServerFeeds.article(from: entry, poster: HotlineServerFeeds.poster(of: feed, at: url), at: url, now: .now).text == "Hello & welcome\n\nhttps://example.com/a")
  }

  @Test func onlyRSSAndAtomAreFeeds() {
    for page in [
      "<html><body>Hi</body></html>",
      "not even XML",
      // Entities of its own could make far more of it than it is.
      "<?xml version=\"1.0\"?><!DOCTYPE rss [<!ENTITY a \"aaaa\">]><rss><channel><item><guid>x</guid><title>&a;</title></item></channel></rss>",
    ] {
      #expect(throws: HotlineServerFeedFailure.notAFeed) { try HotlineServerFeeds.read(Data(page.utf8)) }
    }
  }

  @Test func htmlBecomesTextAsAReaderSeesIt() {
    let html = "<h1>Version 2.0</h1>\n<p>Lots&nbsp;of <b>new</b> things &amp; fixes&#8212;and <a href=\"https://example.com/notes\">notes</a>.</p>\n"
      + "<ul><li>Faster</li><li>Smaller<ol><li>Really</li><li>Truly</li></ol></li></ul>\n"
      + "<script>alert(\"no\")</script><style>p { color: red }</style><!-- hidden -->\n"
      + "<p>Line one<br>Line two</p><pre>  keep   this\n  spacing</pre><p>a < b, and 3 > 2 &bogus; &#x1F600;</p>"
    #expect(HotlineServerFeeds.text(fromHTML: html) == """
      Version 2.0

      Lots of new things & fixes—and notes.

      • Faster
      • Smaller
        1. Really
        2. Truly

      Line one
      Line two

        keep   this
        spacing

      a < b, and 3 > 2 &bogus; 😀
      """)
    // Nothing that can't be shown, or that turns text around, is read from a reference.
    #expect(HotlineServerFeeds.text(fromHTML: "a&#0;b&#x202E;c&#127;d") == "abcd")
    // However it's made, it's read in about one pass, and no more's made of it than an article holds.
    let tags = String(repeating: "<", count: 200_000)
    let start = ContinuousClock.now
    #expect(HotlineServerFeeds.text(fromHTML: String(tags.prefix(50_000))).count == 50_000)
    let most = HotlineServerFeeds.text(fromHTML: tags).utf8.count
    #expect(most > HotlineServerFeeds.outputLimit && most < HotlineServerFeeds.outputLimit + 64)
    #expect(HotlineServerFeeds.outputLimit > HotlineTransactionField.maximumDataSize)
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @Test func htmlBecomesMarkdownAsHotlineShowsIt() throws {
    let base = try #require(URL(string: "https://example.com/news/2.0"))
    let html = "<h2>What’s new</h2><p>Lots of <b> new </b>things, <i>faster</i>, <u>under</u>, <del>gone</del> and <code>code</code>.</p>"
      + "<p>See <a href=\"/notes?a=1&amp;b=2\">the notes</a>, <a href=\"https://example.com/x\">https://example.com/x</a>, "
      + "<a href=\"https://example.com/(y)\">[brackets]</a> and <a href=\"javascript:alert(1)\">this</a>.</p>"
      + "<p><img src=\"shot.png\" alt=\"A [screen] shot\"><img src=\"https://t.example/pixel.gif\" width=\"1\" height=\"1\"></p>"
      + "<blockquote><p>Quoted <b>words</b></p></blockquote><ul><li>One</li><li>Two<ol><li>Deep</li></ol></li></ul>"
      + "<pre>let x = 1\n  indented</pre><hr><p><a href=\"https://example.com/big.png\"><img src=\"https://example.com/thumb.png\" alt=\"Thumb\"></a></p>"
    #expect(HotlineServerFeeds.markdown(fromHTML: html, base: base) == """
      ## What’s new

      Lots of **new** things, *faster*, __under__, ~~gone~~ and `code`.

      See [the notes](https://example.com/notes?a=1&b=2), https://example.com/x, [brackets] https://example.com/%28y%29 and this.

      ![A screen shot](https://example.com/news/shot.png)

      > Quoted **words**

      - One
      - Two
        1. Deep

      ```
      let x = 1
        indented
      ```

      ---

      ![Thumb](https://example.com/thumb.png)
      """)
    // A first heading that only says the title again isn't kept.
    #expect(HotlineServerFeeds.droppingHeading(of: "## Version 2.0\n\nFaster.", saying: "version 2.0") == "Faster.")
    #expect(HotlineServerFeeds.droppingHeading(of: "## What's new\n\nFaster.", saying: "Version 2.0") == "## What's new\n\nFaster.")
    #expect(HotlineServerFeeds.droppingHeading(of: "#hashtag Version 2.0", saying: "hashtag Version 2.0") == "#hashtag Version 2.0")
    // Marks left open are closed, and don't go across lines.
    #expect(HotlineServerFeeds.markdown(fromHTML: "<b>One<br>two", base: nil) == "**One**\n**two**")
    // Titles stay plain.
    #expect(HotlineServerFeeds.text(fromHTML: "<b>Big</b> <a href=\"https://example.com\">news</a>") == "Big news")
    // However links and marks are made, it's read in about one pass.
    let links = String(repeating: "<a href=\"https://example.com/a\"><b>", count: 20_000)
    let start = ContinuousClock.now
    _ = HotlineServerFeeds.markdown(fromHTML: links, base: nil)
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  // MARK: - In a Topic

  @Test func aFeedBringsInWhatsNewOnceAndItsTopicTakesOnlyReplies() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let server = local.server
    let feeds = FeedServer { _ in
      HotlineServerFeedResponse(status: 200, body: Self.rss([("r3", "Three", 3), ("r2", "Two", 2), ("r1", "One", 1)]), etag: "\"v1\"")
    }
    await server.setFeedFetch { try await feeds.fetch($0) }
    let releases = try await server.makeNewsItem(.category, named: "Releases", in: 0)
    try await server.setNewsFeed(" https://example.com/feed.xml ", for: releases)
    #expect(try await local.database.newsItems(in: 0).first { $0.name == "Releases" }?.hasFeed == true)

    // Oldest first, as threads, from the feed, by its name.
    #expect(try await server.checkNewsFeed(releases.id) == 3)
    let articles = try await local.database.newsArticles(in: releases.id)
    #expect(articles.map(\.titleText) == ["One", "Two", "Three"])
    #expect(articles.map(\.parent) == [0, 0, 0])
    #expect(articles.first?.poster == "Releases Feed")
    #expect(articles.first?.posted == Self.date("2026-11-01T10:00:00Z"))
    let feed = try #require(try await server.newsFeed(for: releases.id))
    #expect(feed.url.absoluteString == "https://example.com/feed.xml")
    #expect(feed.title == "Releases Feed")
    #expect(feed.problem == nil)
    #expect(feed.checked != nil)

    // Unchanged, it says so, asked with what it said last time.
    await feeds.answer { request in
      request.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" ? HotlineServerFeedResponse(status: 304) : HotlineServerFeedResponse(status: 500)
    }
    #expect(try await server.checkNewsFeed(releases.id) == 0)

    // Only what's new comes in, and what's been deleted doesn't come back.
    try await server.deleteNewsArticles([(releases.id, 2)])
    await feeds.answer { _ in
      HotlineServerFeedResponse(status: 200, body: Self.rss([("r4", "Four", 4), ("r3", "Three", 3), ("r2", "Two", 2), ("r1", "One", 1)]), etag: "\"v2\"")
    }
    #expect(try await server.checkNewsFeed(releases.id) == 1)
    #expect(try await local.database.newsArticles(in: releases.id).map(\.titleText) == ["One", "Three", "Four"])

    // People reply, but don't start threads, nor reply to what isn't there, which would.
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let onlyReplies = "Articles in “Releases” come from a feed, so you can only reply to them."
    await ServerFilesTests.expect(onlyReplies) {
      try await ada.client.postNewsArticle(title: "Mine", text: "Hello", path: ["Releases"])
    }
    await ServerFilesTests.expect("The article you're replying to isn't there anymore.") {
      try await ada.client.postNewsArticle(title: "Re: Two", text: "Hello", path: ["Releases"], parentID: 2)
    }
    try await ada.client.postNewsArticle(title: "Re: One", text: "Nice", path: ["Releases"], parentID: 1)
    #expect(try await ada.client.getNewsArticles(path: ["Releases"]).map(\.title) == ["One", "Re: One", "Three", "Four"])

    // In Activity, as the feed's doing.
    await server.writeActivity()
    let added = try await local.database.activity(of: nil, limit: 50).filter { $0.kind == .newsFeedImported }.map { HostActivityText.line(for: $0, shownFor: nil) }
    #expect(Set(added.map(\.title)) == ["Added 3 articles from example.com", "Added 1 article from example.com"])
    #expect(added.allSatisfy { $0.subtitle == "In “Releases”" })

    // Without its feed, it's a topic like any other, with what came from it kept.
    try await server.setNewsFeed(nil, for: releases)
    try await ada.client.postNewsArticle(title: "Mine", text: "Hello", path: ["Releases"])
    #expect(try await local.database.newsArticles(in: releases.id).count == 5)
  }

  @Test func whyAFeedCouldntBeCheckedIsKeptAndNothingsLost() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let server = local.server
    let feeds = FeedServer { _ in HotlineServerFeedResponse(status: 200, body: Self.rss([("r1", "One", 1)])) }
    await server.setFeedFetch { try await feeds.fetch($0) }
    let topic = try await server.makeNewsItem(.category, named: "Releases", in: 0)
    try await server.setNewsFeed("https://example.com/feed.xml", for: topic)
    #expect(try await server.checkNewsFeed(topic.id) == 1)

    let failures: [(answer: @Sendable (URLRequest) throws -> HotlineServerFeedResponse, failure: HotlineServerFeedFailure)] = [
      ({ _ in throw URLError(.timedOut) }, .unreachable("It didn't answer in time.")),
      ({ _ in throw URLError(.cannotFindHost) }, .unreachable("Its server couldn't be found.")),
      ({ _ in HotlineServerFeedResponse(status: 404) }, .status(404)),
      ({ _ in HotlineServerFeedResponse(status: 200, body: Data("<html><body>Hi</body></html>".utf8)) }, .notAFeed),
      ({ _ in HotlineServerFeedResponse(status: 200, body: Data(count: HotlineServerFeeds.sizeLimit + 1)) }, .tooBig),
    ]
    for (answer, failure) in failures {
      await feeds.answer(answer)
      await #expect(throws: failure) { try await server.checkNewsFeed(topic.id) }
      #expect(try await server.newsFeed(for: topic.id)?.problem == failure.errorDescription)
      #expect(try await local.database.newsArticles(in: topic.id).count == 1)
    }
    // Once it works again, what went wrong is forgotten.
    await feeds.answer { _ in HotlineServerFeedResponse(status: 200, body: Self.rss([("r1", "One", 1)])) }
    #expect(try await server.checkNewsFeed(topic.id) == 0)
    #expect(try await server.newsFeed(for: topic.id)?.problem == nil)
  }

  @Test func onlyATopicTakesAFeedAtAWebAddressWithoutAPassword() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let server = local.server
    let games = try await server.makeNewsItem(.bundle, named: "Games", in: 0)
    let topic = try await server.makeNewsItem(.category, named: "Releases", in: 0)
    await #expect(throws: HotlineServerFeedFailure.notATopic) {
      try await server.setNewsFeed("https://example.com/feed.xml", for: games)
    }
    // Only https, as this Mac fetches nothing else unencrypted.
    for address in [
      "ftp://example.com/feed.xml", "https://ada:secret@example.com/feed.xml", "example.com/feed.xml", "http://example.com/feed.xml",
      "javascript:alert(1)", "https:///feed.xml", "https://example.com/" + String(repeating: "a", count: 2_100),
    ] {
      await #expect(throws: HotlineServerFeedFailure.unusableAddress) { try await server.setNewsFeed(address, for: topic) }
    }
    #expect(try await server.newsFeed(for: topic.id) == nil)
    try await server.setNewsFeed("https://example.com/feed.xml", for: topic)
    #expect(try await server.newsFeed(for: topic.id)?.url.absoluteString == "https://example.com/feed.xml")
    try await server.setNewsFeed("   ", for: topic)
    #expect(try await server.newsFeed(for: topic.id) == nil)
  }

  @Test func aStaleFeedIsCheckedAsItsTopicIsOpened() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let feeds = FeedServer { _ in HotlineServerFeedResponse(status: 200, body: Self.rss([("r1", "One", 1)])) }
    await local.server.setFeedFetch { try await feeds.fetch($0) }
    let topic = try await local.server.makeNewsItem(.category, named: "Releases", in: 0)
    try await local.server.setNewsFeed("https://example.com/feed.xml", for: topic)
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    // Answered at once with what's there, which is nothing yet, and checked meanwhile.
    #expect(try await ada.client.getNewsArticles(path: ["Releases"]).isEmpty)
    let checked = await eventually { (try? await local.database.newsArticles(in: topic.id).count) == 1 ? true : nil }
    #expect(checked == true)
    #expect(try await ada.client.getNewsArticles(path: ["Releases"]).map(\.title) == ["One"])
    // Checked just now, it isn't again.
    let asked = await feeds.requests.count
    _ = try await ada.client.getNewsArticles(path: ["Releases"])
    try await Task.sleep(for: .milliseconds(300))
    #expect(await feeds.requests.count == asked)
    // Once it's due as it's opened, a quarter of an hour on, it is.
    try await local.database.run("UPDATE news_feeds SET opened_due = ?2 WHERE topic = ?1", [.integer(topic.id), .double(Date.now.timeIntervalSince1970 - 1)])
    _ = try await ada.client.getNewsArticles(path: ["Releases"])
    let again = await eventually { await feeds.requests.count > asked ? true : nil }
    #expect(again == true)
  }

  @Test func feedsGoWithACopyOfTheServer() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "Feeds \(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(component: "Server.sqlite")
    let database = try HotlineServerDatabase(url: url)
    let topic = try await database.makeNewsItem(.category, named: "Releases", in: 0)
    let address = try #require(URL(string: "https://example.com/feed.xml"))
    try await database.setNewsFeed(address, for: topic.id)
    let taken = HotlineServerDatabase.FeedArticle(identity: Data(repeating: 7, count: 32), title: HotlineServerText.Said("One"), poster: "Feed", posted: .now, body: HotlineServerText.Said("Hello"))
    #expect(try await database.importNewsFeed(topic.id, url: address, articles: [taken], title: "Releases Feed", etag: "\"v1\"", lastModified: nil, at: .now, timing: Self.anyTiming).added == 1)
    await database.close()

    let contents = try HotlineServerDatabase.readUntrusted(url)
    let copy = try HotlineServerDatabase(url: nil)
    try await copy.insert(contents)
    let copied = try #require(try await copy.newsItems(in: 0).first { $0.name == "Releases" })
    #expect(copied.hasFeed)
    let feed = try #require(try await copy.newsFeed(for: copied.id))
    #expect(feed.url == address)
    #expect(feed.title == "Releases Feed")
    #expect(feed.isPaused)
    // What was taken from it there isn't taken again here.
    #expect(try await copy.importNewsFeed(copied.id, url: address, articles: [taken], title: nil, etag: nil, lastModified: nil, at: .now, timing: Self.anyTiming).added == 0)
  }

  // MARK: - How Often Feeds Are Checked

  @Test func feedsAreLeftAsLongAsTheyAskAndLongerEachTimeTheyFail() throws {
    func waits(_ failures: Int, _ asked: TimeInterval?) -> [TimeInterval] {
      let waits = HotlineServerFeeds.waits(failures: failures, asked: asked)
      return [waits.alone, waits.opened]
    }
    // Half an hour by itself, and a quarter as its topic's opened, or longer as it asks, to a day.
    #expect(waits(0, nil) == [1_800, 900])
    #expect(waits(0, 60) == [1_800, 900])
    #expect(waits(0, 1_200) == [1_800, 1_200])
    #expect(waits(0, 7_200) == [7_200, 7_200])
    #expect(waits(0, 864_000) == [86_400, 86_400])
    // Failing, half an hour, doubled each time, up to a day, or as long as its server asks.
    #expect([1, 2, 3, 4, 5, 6, 7, 1_000].map { waits($0, nil) } == [1_800, 3_600, 7_200, 14_400, 28_800, 57_600, 86_400, 86_400].map { [$0, $0] })
    #expect(waits(1, 10_800) == [10_800, 10_800])

    // How long a response says it's fresh, and how long a server asks to be left.
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let sent = Date(timeIntervalSince1970: 1_700_000_000)
    let expires = (sent + 5_400).formatted(Date.HTTPFormatStyle())
    #expect(HotlineServerFeeds.freshness(cacheControl: "public, max-age=3600", expires: nil, date: nil, now: now) == 3_600)
    #expect(HotlineServerFeeds.freshness(cacheControl: "max-age=0, private, must-revalidate", expires: nil, date: nil, now: now) == 0)
    #expect(HotlineServerFeeds.freshness(cacheControl: "no-cache", expires: nil, date: nil, now: now) == nil)
    #expect(HotlineServerFeeds.freshness(cacheControl: nil, expires: expires, date: sent.formatted(Date.HTTPFormatStyle()), now: now) == 5_400)
    #expect(HotlineServerFeeds.freshness(cacheControl: "max-age=60", expires: expires, date: nil, now: now) == 60)
    #expect(HotlineServerFeeds.freshness(cacheControl: nil, expires: "0", date: nil, now: now) == nil)
    #expect(HotlineServerFeeds.retryAfter("120", now: now) == 120)
    #expect(HotlineServerFeeds.retryAfter((now + 7_200).formatted(Date.HTTPFormatStyle()), now: now) == 7_200)
    #expect(HotlineServerFeeds.retryAfter("soon", now: now) == nil)
  }

  @Test func aFeedSaysHowLongToLeaveIt() throws {
    let sy = "xmlns:sy=\"http://purl.org/rss/1.0/modules/syndication/\""
    func wait(_ channel: String) throws -> TimeInterval? {
      try HotlineServerFeeds.read(Data("<rss \(sy)><channel><title>T</title>\(channel)<item><guid>a</guid><ttl>999</ttl></item></channel></rss>".utf8)).wait
    }
    // Not by an entry's ttl, which isn't the feed's.
    #expect(try wait("") == nil)
    #expect(try wait("<ttl>120</ttl>") == 7_200)
    #expect(try wait("<sy:updatePeriod>hourly</sy:updatePeriod><sy:updateFrequency>2</sy:updateFrequency>") == 1_800)
    #expect(try wait("<sy:updateFrequency>4</sy:updateFrequency>") == 21_600)
    #expect(try wait("<sy:updatePeriod>weekly</sy:updatePeriod>") == 604_800)
    #expect(try wait("<ttl>60</ttl><sy:updatePeriod>daily</sy:updatePeriod>") == 86_400)
    #expect(try wait("<ttl>-5</ttl><sy:updatePeriod>often</sy:updatePeriod><sy:updateFrequency>0</sy:updateFrequency>") == nil)
    // RSS 1.0 says it in its channel too.
    let rdf = "<rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\" xmlns=\"http://purl.org/rss/1.0/\" \(sy)><channel rdf:about=\"x\"><sy:updatePeriod>hourly</sy:updatePeriod></channel><item rdf:about=\"a\"><title>A</title></item></rdf:RDF>"
    #expect(try HotlineServerFeeds.read(Data(rdf.utf8)).wait == 3_600)
  }

  @Test func checksFollowTheFeedAndBackOffWhileItFails() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let feeds = FeedServer { _ in HotlineServerFeedResponse(status: 503) }
    await local.server.setFeedFetch { try await feeds.fetch($0) }
    let topic = try await local.server.makeNewsItem(.category, named: "Releases", in: 0)
    try await local.server.setNewsFeed("https://example.com/feed.xml", for: topic)
    func timing() async throws -> HotlineServerDatabase.FeedTiming {
      try #require(try await local.database.newsFeedTiming(for: topic.id))
    }
    func isAbout(_ date: Date, _ wait: TimeInterval) -> Bool {
      abs(date.timeIntervalSinceNow - wait) < 60
    }

    // Failing, it's left half an hour, then an hour, or as long as its server asks.
    _ = try? await local.server.checkNewsFeed(topic.id)
    var now = try await timing()
    #expect(now.failures == 1 && isAbout(now.due, 1_800) && isAbout(now.openedDue, 1_800))
    _ = try? await local.server.checkNewsFeed(topic.id)
    now = try await timing()
    #expect(now.failures == 2 && isAbout(now.due, 3_600))
    await feeds.answer { _ in HotlineServerFeedResponse(status: 429, retryAfter: 10_800) }
    _ = try? await local.server.checkNewsFeed(topic.id)
    now = try await timing()
    #expect(now.failures == 3 && isAbout(now.due, 10_800))

    // Read, it's left as long as it asks, which is kept while it hasn't changed.
    await feeds.answer { _ in HotlineServerFeedResponse(status: 200, body: Self.rss([("r1", "One", 1)], ttl: 120), etag: "\"v1\"") }
    #expect(try await local.server.checkNewsFeed(topic.id) == 1)
    now = try await timing()
    #expect(now.failures == 0 && now.feedWait == 7_200 && isAbout(now.due, 7_200) && isAbout(now.openedDue, 7_200))
    await feeds.answer { _ in HotlineServerFeedResponse(status: 304) }
    #expect(try await local.server.checkNewsFeed(topic.id) == 0)
    now = try await timing()
    #expect(now.feedWait == 7_200 && isAbout(now.due, 7_200))
    // Or as long as its server says it's fresh, when that's longer.
    await feeds.answer { _ in HotlineServerFeedResponse(status: 304, freshFor: 14_400) }
    #expect(try await local.server.checkNewsFeed(topic.id) == 0)
    #expect(isAbout(try await timing().due, 14_400))

    // Another address starts over, due at once.
    try await local.server.setNewsFeed("https://example.com/other.xml", for: topic)
    #expect(try await local.database.newsFeedTiming(for: topic.id) == nil)
    #expect(try await local.database.newsFeedsDue(at: .now) == [topic.id])
  }

  @Test func aFeedCheckedAMomentAgoIsntCheckedAgainAsTheServerRestarts() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let feeds = FeedServer { _ in HotlineServerFeedResponse(status: 200, body: Self.rss([("r1", "One", 1)])) }
    await local.server.setFeedFetch { try await feeds.fetch($0) }
    let releases = try await local.server.makeNewsItem(.category, named: "Releases", in: 0)
    let notes = try await local.server.makeNewsItem(.category, named: "Notes", in: 0)
    try await local.server.setNewsFeed("https://example.com/releases.xml", for: releases)
    try await local.server.setNewsFeed("https://example.com/notes.xml", for: notes)
    #expect(try await local.server.checkNewsFeed(releases.id) == 1)

    // Started again, the feed that's never been checked is, and the one checked a moment ago isn't.
    await local.server.stop()
    try await local.server.start()
    let checked = await eventually { (try? await local.database.newsArticles(in: notes.id).count) == 1 ? true : nil }
    #expect(checked == true)
    try await Task.sleep(for: .milliseconds(300))
    #expect(await feeds.requests.map { $0.url?.lastPathComponent } == ["releases.xml", "notes.xml"])
  }

  // MARK: - What a Feed Can't Do

  @Test func onlyAddressesOnTheInternetAreFollowed() throws {
    let addresses: [(String, Bool)] = [
      ("https://example.com/feed.xml", true), ("https://8.8.8.8/feed", true), ("https://[2606:4700::1111]/feed", true),
      ("https://localhost/feed", false), ("https://printer.local/feed", false), ("https://router/feed", false), ("https://nas.lan/feed", false),
      ("https://127.0.0.1/feed", false), ("https://2130706433/feed", false), ("https://0x7f.1/feed", false), ("https://10.1.2.3/", false),
      ("https://172.16.5.4/", false), ("https://192.168.1.1/", false), ("https://169.254.169.254/latest", false), ("https://100.64.0.1/", false),
      ("https://[::1]/", false), ("https://[fe80::1]/", false), ("https://[fd00::1]/", false), ("https://[::ffff:127.0.0.1]/", false),
    ]
    for (address, isPublic) in addresses {
      let url = try #require(URL(string: address))
      #expect(HotlineServerFeeds.isPublic(url) == isPublic, "\(address)")
    }
    // Redirects go only to https on the internet, never down to http.
    #expect(HotlineServerFeeds.allowsRedirect(to: try #require(URL(string: "https://feeds.example.com/x"))))
    #expect(!HotlineServerFeeds.allowsRedirect(to: try #require(URL(string: "http://feeds.example.com/x"))))
    #expect(!HotlineServerFeeds.allowsRedirect(to: try #require(URL(string: "https://192.168.1.1/x"))))
  }

  @Test func hostileHTMLTakesNoLongerThanItIsLong() throws {
    let base = try #require(URL(string: "https://example.com/" + String(repeating: "a", count: 2_000)))
    let hostile = [
      String(repeating: "<a", count: 65_536),
      "<pre>" + String(repeating: "\n", count: 131_072) + String(repeating: "<br>", count: 2_000),
      String(repeating: "<a href=x>y</a>", count: 32_768),
      String(repeating: "<img src=x>", count: 36_000),
      String(repeating: "<a x=\"", count: 40_000),
      String(repeating: String(repeating: "<a x=\"", count: 600) + ">", count: 60),
    ]
    for html in hostile {
      let start = ContinuousClock.now
      let markdown = HotlineServerFeeds.markdown(fromHTML: html, base: base)
      #expect(ContinuousClock.now - start < .seconds(1))
      #expect(markdown.utf8.count <= HotlineServerFeeds.outputLimit + 4_096)
    }
    // An unquoted address that ends in "/" is still its link's.
    #expect(HotlineServerFeeds.markdown(fromHTML: "<a href=https://a.co/>x</a>", base: nil) == "[x](https://a.co/)")
  }

  @Test func feedsAreReadOnceOverAndDeclareNoEntities() throws {
    // An entry's dates are read once, however many it has.
    let dates = String(repeating: "<pubDate>not a date</pubDate><updated>nor this</updated>", count: 4_000)
    let start = ContinuousClock.now
    let read = try HotlineServerFeeds.read(Data("<rss><channel><item><guid>a</guid>\(dates)</item></channel></rss>".utf8))
    #expect(ContinuousClock.now - start < .seconds(1))
    #expect(read.entries.count == 1)
    #expect(read.entries.first?.date == nil)
    // An entity it declares is refused, however it's hidden, but not text that mentions one.
    let declaring = [
      "<!-- <a --><!DOCTYPE rss [<!ENTITY a \"aaaa\">]><rss><channel><item><guid>&a;</guid></item></channel></rss>",
      "<!DOCTYPE rss [<!ENTITY % p \"<!ENTITY a 'aaaa'>\"> %p;]><rss><channel><item><guid>&a;</guid></item></channel></rss>",
    ]
    for feed in declaring {
      #expect(throws: HotlineServerFeedFailure.notAFeed) { try HotlineServerFeeds.read(Data(feed.utf8)) }
      let wide = Data([0xFF, 0xFE]) + (feed.data(using: .utf16LittleEndian) ?? Data())
      #expect(throws: HotlineServerFeedFailure.notAFeed) { try HotlineServerFeeds.read(wide) }
    }
    let mentions = "<rss><channel><item><guid>a</guid><description><![CDATA[Use <!ENTITY with care]]></description></item></channel></rss>"
    #expect(try HotlineServerFeeds.read(Data(mentions.utf8)).entries.first?.summary == "Use <!ENTITY with care")
    let wide = Data([0xFF, 0xFE]) + (mentions.data(using: .utf16LittleEndian) ?? Data())
    #expect(try HotlineServerFeeds.read(wide).entries.first?.summary == "Use <!ENTITY with care")
    // What an entity outside it says is never read, from a file or anywhere else.
    let outside = FileManager.default.temporaryDirectory.appending(component: "FeedEntity-\(UUID()).txt")
    try Data("secret".utf8).write(to: outside)
    defer { try? FileManager.default.removeItem(at: outside) }
    for declaration in ["SYSTEM \"\(outside.absoluteString)\"", "PUBLIC \"-//x\" \"\(outside.absoluteString)\""] {
      let reaching = "<!DOCTYPE rss [<!ENTITY x \(declaration)>]><rss><channel><item><guid>a&x;</guid><title>&x;</title></item></channel></rss>"
      let reached = try? HotlineServerFeeds.read(Data(reaching.utf8))
      #expect(reached?.entries.contains { ($0.guid ?? "").contains("secret") || $0.title.contains("secret") } != true)
    }
  }

  @Test func aFeedFromABackupWaitsForTheHost() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let feeds = FeedServer { _ in HotlineServerFeedResponse(status: 200, body: Self.rss([("r1", "One", 1)])) }
    await local.server.setFeedFetch { try await feeds.fetch($0) }
    let topic = try await local.server.makeNewsItem(.category, named: "Releases", in: 0)
    try await local.server.setNewsFeed("https://example.com/feed.xml", for: topic)
    // As a backup leaves it.
    try await local.database.run("UPDATE news_feeds SET paused = 1 WHERE topic = ?1", [.integer(topic.id)])
    #expect(try await local.server.newsFeed(for: topic.id)?.isPaused == true)

    // Opening its topic doesn't check it.
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    _ = try await ada.client.getNewsArticles(path: ["Releases"])
    try await Task.sleep(for: .milliseconds(300))
    #expect(await feeds.requests.isEmpty)
    // The host checking it starts it, from then on.
    #expect(try await local.server.checkNewsFeed(topic.id) == 1)
    #expect(try await local.server.newsFeed(for: topic.id)?.isPaused == false)
  }

  @Test func stoppingTheServerStopsItsChecks() async throws {
    let local = try await LocalServer.start()
    let feeds = FeedServer { _ in HotlineServerFeedResponse(status: 200, body: Self.rss([("r1", "One", 1)])) }
    await feeds.wait(.seconds(30))
    await local.server.setFeedFetch { try await feeds.fetch($0) }
    let topic = try await local.server.makeNewsItem(.category, named: "Releases", in: 0)
    try await local.server.setNewsFeed("https://example.com/feed.xml", for: topic)
    let checking = Task { try await local.server.checkNewsFeed(topic.id) }
    let asked = await eventually { await feeds.requests.isEmpty ? nil : true }
    #expect(asked == true)
    let start = ContinuousClock.now
    await local.stop()
    await #expect(throws: CancellationError.self) { try await checking.value }
    #expect(ContinuousClock.now - start < .seconds(5))
    #expect(try await local.database.newsArticles(in: topic.id).isEmpty)
  }

  @Test func noMoreThanTwoFeedsAreCheckedAtOnce() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let feeds = FeedServer { _ in HotlineServerFeedResponse(status: 200, body: Self.rss([("r1", "One", 1)])) }
    await feeds.wait(.milliseconds(300))
    await local.server.setFeedFetch { try await feeds.fetch($0) }
    var topics: [Int64] = []
    for name in ["A", "B", "C", "D"] {
      let topic = try await local.server.makeNewsItem(.category, named: name, in: 0)
      try await local.server.setNewsFeed("https://example.com/\(name).xml", for: topic)
      topics.append(topic.id)
    }
    let server = local.server
    try await withThrowingTaskGroup(of: Void.self) { group in
      for topic in topics {
        group.addTask { _ = try await server.checkNewsFeed(topic) }
      }
      try await group.waitForAll()
    }
    #expect(await feeds.mostAtOnce == 2)
    for topic in topics {
      #expect(try await local.database.newsArticles(in: topic).count == 1)
    }
  }

  // MARK: -

  /// An RSS feed of items, newest first, as most are, each with its GUID, title, and the day of
  /// November it's from.
  static let anyTiming = HotlineServerDatabase.FeedTiming(due: .now, openedDue: .now, failures: 0, feedWait: nil)

  nonisolated static func rss(_ items: [(guid: String, title: String, day: Int)], ttl: Int? = nil) -> Data {
    let entries = items.map { item in
      "<item><title>\(item.title)</title><guid>\(item.guid)</guid><pubDate>\(item.day) Nov 2026 10:00:00 GMT</pubDate><description>About \(item.title)</description></item>"
    }.joined()
    let ttl = ttl.map { "<ttl>\($0)</ttl>" } ?? ""
    return Data("<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Releases Feed</title>\(ttl)\(entries)</channel></rss>".utf8)
  }

  nonisolated static func date(_ iso: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = iso.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
    return formatter.date(from: iso)
  }

  static let rssSample = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:media="http://search.yahoo.com/mrss/" xmlns:atom="http://www.w3.org/2005/Atom">
    <channel>
    <title>Rusty Releases</title>
    <atom:link href="https://example.com/feed.xml" rel="self"/>
    <image><title>Not the feed's title</title><url>https://example.com/logo.png</url></image>
    <item>
    <media:title>Not this</media:title>
    <title>Version 2.0</title>
    <link>https://example.com/2.0</link>
    <guid isPermaLink="false">release-2.0</guid>
    <pubDate>Wed, 25 Nov 2026 10:00:00 GMT</pubDate>
    <dc:creator>Ada</dc:creator>
    <description>&lt;p&gt;Short&lt;/p&gt;</description>
    <content:encoded><![CDATA[<p>Faster &amp; smaller.</p>]]></content:encoded>
    <enclosure url="https://example.com/2.0.zip" length="1" type="application/zip"/>
    </item>
    <item>
    <title>Version 1.0</title>
    <link>https://example.com/1.0</link>
    <pubDate>Tue, 24 Nov 2026 10:00:00 +0000</pubDate>
    <author>bea@example.com (Bea)</author>
    <description>First one.</description>
    </item>
    <item>
    <title>No way to know it</title>
    <description>Skipped</description>
    </item>
    </channel>
    </rss>
    """

  static let atomSample = """
    <?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
    <title type="text">Mobius Releases</title>
    <author><name>Jeff</name></author>
    <entry>
    <id>tag:github.com,2008:Repository/1/v0.25</id>
    <title type="html">v0.25 &amp;lt;beta&amp;gt;</title>
    <link rel="alternate" href="https://github.com/jhalter/mobius/releases/tag/v0.25"/>
    <link rel="enclosure" href="https://example.com/mobius.tgz"/>
    <updated>2026-11-20T12:00:00Z</updated>
    <published>2026-11-19T12:00:00.123Z</published>
    <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>Feeds &amp; more.</p><ul><li>One</li></ul><p><a href="https://example.com/x">Read</a></p></div></content>
    </entry>
    <entry>
    <id>tag:2</id>
    <title>Plain</title>
    <updated>2026-11-21T12:00:00+01:00</updated>
    <summary type="text">5 &lt; 6 and &lt;b&gt; stays</summary>
    </entry>
    </feed>
    """

  static let rdfSample = """
    <?xml version="1.0"?>
    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/">
    <channel rdf:about="https://example.com/"><title>Old School</title></channel>
    <item rdf:about="https://example.com/a"><title>A</title><link>https://example.com/a</link><dc:date>2026-11-01T00:00:00Z</dc:date><dc:creator>Cat</dc:creator><description>Hello &amp;amp; welcome</description></item>
    </rdf:RDF>
    """
}

/// A feed's server, for a test: what it answers, and after how long, what it was asked, and how many
/// it answered at once, at most.
actor FeedServer {
  private(set) var requests: [URLRequest] = []
  private(set) var mostAtOnce = 0
  private var going = 0
  private var delay: Duration?
  private var answering: @Sendable (URLRequest) throws -> HotlineServerFeedResponse

  init(_ answering: @escaping @Sendable (URLRequest) throws -> HotlineServerFeedResponse) {
    self.answering = answering
  }

  /// Answers with this from now on.
  func answer(_ answering: @escaping @Sendable (URLRequest) throws -> HotlineServerFeedResponse) {
    self.answering = answering
  }

  /// Answers after this long from now on.
  func wait(_ delay: Duration?) {
    self.delay = delay
  }

  func fetch(_ request: URLRequest) async throws -> HotlineServerFeedResponse {
    self.requests.append(request)
    self.going += 1
    self.mostAtOnce = max(self.mostAtOnce, self.going)
    defer {
      self.going -= 1
    }
    if let delay = self.delay {
      try await Task.sleep(for: delay)
    }
    return try self.answering(request)
  }
}
