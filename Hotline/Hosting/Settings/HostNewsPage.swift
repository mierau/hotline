#if os(macOS)
import SwiftUI

/// News: whether there's any, and what guests can do with it, then all of it, to browse and tidy
/// as its admin, whether or not your server's on: categories, topics and their threads, which open
/// as the server window's do, to read, make, rename, arrange, move and delete, each category's and
/// topic's settings, a double click away, and topics' feeds. Laid out as the message board's page
/// is: its card, then a heading, then what's in it.
struct HostNewsPage: View {
  let host: ServerHost

  @State private var browser = HostNewsBrowser()
  @State private var selection: Set<String> = []
  /// What's being renamed where it's shown, and the name it's being given.
  @State private var renaming: String?
  @State private var name = ""
  /// What's being made, from New Category or New Topic, the category it goes in, or 0, and where
  /// among what's there, or after it all for nil.
  @State private var making: HotlineServerNewsItem.Kind?
  @State private var makingIn: Int64 = 0
  @State private var makingAt: Int?
  /// What's being asked about deleting.
  @State private var deleting: [HostNewsRow] = []
  /// The article being read, and the category or topic whose settings are open.
  @State private var reading: HostNewsRow?
  @State private var settingsFor: HotlineServerNewsItem?
  /// What couldn't be done, and why, to say so.
  @State private var problem: (title: String, reason: String)?

  /// Your server's news, or with what's open in it, as a test has it.
  init(host: ServerHost, browser: HostNewsBrowser? = nil) {
    self.host = host
    self._browser = State(initialValue: browser ?? HostNewsBrowser())
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      // Off, it's all still here, to tidy before it's on again.
      HostSpaceCard(
        host: self.host, title: "News", line: "Articles and discussions, organized into topics.",
        isOn: self.host.binding(\.hasNews), guests: HostGuestAccess.news
      )
      VStack(alignment: .leading, spacing: 8) {
        self.heading
        self.list
      }
    }
    .padding(20)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .serverBackground(.page)
    .navigationTitle("News")
    // Read again as anything's changed, and every few seconds while it's open, as articles come in.
    .task(id: self.host.activityVersion) {
      while !Task.isCancelled {
        await self.browser.reload(self.host)
        await self.host.countNews()
        try? await Task.sleep(for: .seconds(5))
      }
    }
    .alert(self.deleteTitle, isPresented: Binding {
      !self.deleting.isEmpty
    } set: { shown in
      if !shown {
        self.deleting = []
      }
    }) {
      Button("Delete", role: .destructive) {
        self.delete(self.deleting)
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(self.deleteMessage)
    }
    .alert(self.problem?.title ?? "", isPresented: Binding {
      self.problem != nil
    } set: { shown in
      if !shown {
        self.problem = nil
      }
    }) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(self.problem?.reason ?? "")
    }
    .sheet(item: self.$reading) { row in
      if let place = row.article {
        HostNewsArticleSheet(host: self.host, topic: place.topic, article: place.article) {
          self.delete([row])
        }
      }
    }
    .sheet(item: self.$settingsFor, onDismiss: {
      Task {
        await self.browser.reload(self.host)
      }
    }) { item in
      if item.kind == .bundle {
        HostNewsCategorySheet(host: self.host, category: item) {
          self.delete(item)
        }
      } else {
        HostNewsTopicSheet(host: self.host, topic: item) {
          self.delete(item)
        }
      }
    }
  }

  // MARK: - Heading

  /// Headed as the board's posts are, with how many topics there are, beside small capsules for
  /// making a category or topic, which ask for its name as the server window does.
  private var heading: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      let topics = self.host.newsCounts?.topics ?? 0
      Text(topics == 0 ? "Topics" : topics == 1 ? "1 Topic" : "\(topics.formatted()) Topics")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 8)
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Button("New Category") {
          self.startMaking(.bundle)
        }
        .help("Make a category, to put topics in")
        .popover(isPresented: self.isMaking(.bundle), arrowEdge: .bottom) {
          NewNewsItemPopover(title: "New Category", placeholder: "Category Name", defaultName: "Untitled Category") { name in
            self.make(.bundle, named: name)
          }
        }
        Button("New Topic") {
          self.startMaking(.category)
        }
        .help("Make a topic, for articles")
        .popover(isPresented: self.isMaking(.category), arrowEdge: .bottom) {
          NewNewsItemPopover(title: "New Topic", placeholder: "Topic Name", defaultName: "Untitled Topic") { name in
            self.make(.category, named: name)
          }
        }
      }
      .buttonStyle(.bordered)
      .buttonBorderShape(.capsule)
      .controlSize(.small)
    }
    .padding(.horizontal, 10)
  }

  // MARK: - Browser

  /// Everything in the news, a level at a time, as each is opened, on a card, as the board's posts
  /// are. Something dropped on a row goes before or after it, or into it, for a category, and on
  /// its empty space, after everything at the top.
  private var list: some View {
    List(selection: self.$selection) {
      ForEach(self.browser.rows) { row in
        HostNewsRowView(row: row, feedProblem: row.item.flatMap { self.browser.feedProblems[$0.id] }, isRenaming: self.renaming == row.id, name: self.$name) {
          self.toggle(row)
        } finishRenaming: {
          self.finishRenaming(row)
        } cancelRenaming: {
          self.renaming = nil
        } drop: { ids, place in
          self.drop(ids, place, on: row)
        }
        .tag(row.id)
        // Without lines between them, as an outline in the Finder and the server window has.
        .listRowSeparator(.hidden)
      }
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .background(.serverSurface(.post))
    .clipShape(.rect(cornerRadius: 12))
    .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)
    .overlay {
      if self.browser.isLoaded, self.browser.rows.isEmpty {
        Text("No topics yet")
          .foregroundStyle(.secondary)
      }
    }
    .contextMenu(forSelectionType: String.self) { ids in
      self.menu(for: ids)
    } primaryAction: { ids in
      self.open(ids)
    }
    .onDeleteCommand {
      self.askToDelete(self.selection)
    }
    // Return renames what's selected, as in the Finder, when it's one category or topic, and the
    // arrows open and close it.
    .onKeyPress(.return) {
      self.startRenaming() ? .handled : .ignored
    }
    .onKeyPress(.rightArrow) {
      self.openSelected(true) ? .handled : .ignored
    }
    .onKeyPress(.leftArrow) {
      self.openSelected(false) ? .handled : .ignored
    }
    .dropDestination(for: String.self) { ids, _ in
      let items = self.dragged(ids)
      if !items.isEmpty {
        self.move(items, into: 0, at: self.browser.endIndex(in: 0, moving: items))
      }
    }
  }

  /// What can be done with what's right-clicked: making something in it, for a category, renaming
  /// and moving categories and topics, setting up a topic's feed, reading an article, and deleting
  /// any of it. On nothing, making something at the top.
  @ViewBuilder
  private func menu(for ids: Set<String>) -> some View {
    let rows = self.browser.rows(ids)
    let items = rows.compactMap(\.item)
    if rows.isEmpty {
      Button("New Category") {
        self.startMaking(.bundle, in: 0)
      }
      Button("New Topic") {
        self.startMaking(.category, in: 0)
      }
      Divider()
      Button("Sort by Name") {
        self.sort(0)
      }
      .disabled((self.browser.items[0] ?? []).count < 2)
    } else {
      if rows.count == 1, let row = rows.first {
        if let item = row.item {
          Button(item.kind == .bundle ? "Category Settings…" : "Topic Settings…") {
            self.settingsFor = item
          }
          Divider()
          if item.kind == .bundle {
            Button("New Category") {
              self.startMaking(.bundle, in: item.id)
            }
            Button("New Topic") {
              self.startMaking(.category, in: item.id)
            }
            Divider()
          }
          Button("Rename") {
            self.startRenaming(row)
          }
        } else {
          Button("Open") {
            self.reading = row
          }
        }
      }
      if !items.isEmpty, items.count == rows.count {
        self.moveMenu(for: items)
        // The level they're in, when they're all in one.
        if let parent = items.first?.parent, items.allSatisfy({ $0.parent == parent }) {
          Button("Sort by Name") {
            self.sort(parent)
          }
          .disabled((self.browser.items[parent] ?? []).count < 2)
        }
      }
      if rows.count == 1, let topic = items.first, topic.hasFeed {
        Divider()
        Button("Check Feeds Now") {
          self.checkFeeds(topic)
        }
      }
      Divider()
      Button("Delete…", role: .destructive) {
        self.askToDelete(ids)
      }
    }
  }

  /// Where categories and topics can go: the top, and every category but those, and what's in
  /// them, each by the names on the way to it.
  private func moveMenu(for items: [HotlineServerNewsItem]) -> some View {
    Menu("Move To") {
      Button("Top of News") {
        self.move(items, into: 0)
      }
      .disabled(items.allSatisfy { $0.parent == 0 })
      let categories = self.browser.categories.filter { category in
        !items.contains { self.browser.category(category.id, isWithin: $0) }
      }
      if !categories.isEmpty {
        Divider()
      }
      ForEach(categories) { category in
        Button(category.path.joined(separator: " ▸ ")) {
          self.move(items, into: category.id)
        }
        .disabled(items.allSatisfy { $0.parent == category.id })
      }
    }
  }

  // MARK: - Doing

  /// A double click: a category's or topic's settings open, and an article's read.
  private func open(_ ids: Set<String>) {
    guard ids.count == 1, let id = ids.first, let row = self.browser.row(id) else {
      return
    }
    if let item = row.item {
      self.settingsFor = item
    } else {
      self.reading = row
    }
  }

  /// → and ←: opening or closing what's selected, when it's one row that opens, and isn't already.
  private func openSelected(_ opening: Bool) -> Bool {
    guard self.renaming == nil, self.selection.count == 1, let id = self.selection.first, let row = self.browser.row(id), row.opens, row.isOpen != opening else {
      return false
    }
    self.toggle(row)
    return true
  }

  private func toggle(_ row: HostNewsRow) {
    Task {
      await self.browser.toggle(row, host: self.host)
    }
  }

  /// Making a category or topic, in `parent`, after what's there, or for nil, where what's selected
  /// is: in it, for a category, and just after it, for anything else, or at the top.
  private func startMaking(_ kind: HotlineServerNewsItem.Kind, in parent: Int64? = nil) {
    if let parent {
      (self.makingIn, self.makingAt) = (parent, nil)
    } else {
      (self.makingIn, self.makingAt) = self.browser.newPlace(in: self.selection)
    }
    self.making = kind
  }

  private func isMaking(_ kind: HotlineServerNewsItem.Kind) -> Binding<Bool> {
    Binding {
      self.making == kind
    } set: { shown in
      if !shown, self.making == kind {
        self.making = nil
      }
    }
  }

  private func make(_ kind: HotlineServerNewsItem.Kind, named name: String) {
    let parent = self.makingIn
    let index = self.makingAt
    Task {
      do {
        let item = try await self.host.makeNewsItem(kind, named: name, in: parent, at: index)
        // Shown where it went, and selected.
        if parent != 0 {
          self.browser.open(HostNewsRow.itemID(parent))
        }
        await self.browser.reload(self.host)
        self.selection = [HostNewsRow.itemID(item.id)]
      } catch {
        self.problem = (kind == .bundle ? "The category couldn't be made" : "The topic couldn't be made", error.localizedDescription)
      }
    }
  }

  /// Return: renaming what's selected, when it's one category or topic, as in the Finder.
  private func startRenaming() -> Bool {
    guard self.renaming == nil, self.selection.count == 1, let id = self.selection.first, let row = self.browser.row(id), row.item != nil else {
      return false
    }
    self.startRenaming(row)
    return true
  }

  private func startRenaming(_ row: HostNewsRow) {
    guard let item = row.item else {
      return
    }
    self.name = item.name
    self.renaming = row.id
  }

  /// The name given, if it's changed, once it's done with: with Return, or by clicking away.
  private func finishRenaming(_ row: HostNewsRow) {
    guard self.renaming == row.id, let item = row.item else {
      return
    }
    self.renaming = nil
    let name = self.name
    guard name.trimmingCharacters(in: .whitespaces) != item.name else {
      return
    }
    Task {
      do {
        try await self.host.renameNewsItem(item, to: name)
      } catch {
        self.problem = ("“\(item.name)” couldn't be renamed", error.localizedDescription)
      }
      await self.browser.reload(self.host)
    }
  }

  private func move(_ items: [HotlineServerNewsItem], into parent: Int64, at index: Int? = nil) {
    Task {
      do {
        try await self.host.moveNewsItems(items, into: parent, at: index)
      } catch {
        self.problem = (items.count == 1 ? "“\(items[0].name)” couldn't be moved" : "Not everything could be moved", error.localizedDescription)
      }
      // Shown where it went.
      if parent != 0 {
        self.browser.open(HostNewsRow.itemID(parent))
      }
      await self.browser.reload(self.host)
    }
  }

  /// What's dropped on a row, moved where that says: before or after it, or into it, for a
  /// category. Into itself, or what's in it, it goes nowhere.
  private func drop(_ ids: [String], _ place: HostNewsDropPlace, on row: HostNewsRow) {
    let items = self.dragged(ids)
    guard !items.isEmpty else {
      return
    }
    guard let destination = self.browser.destination(of: items, dropped: place, on: row) else {
      NSSound.beep()
      return
    }
    self.move(items, into: destination.parent, at: destination.index)
  }

  /// The categories and topics dragged, by their rows: all that's selected, when what was dragged
  /// is, as in the Finder, in the order they're shown.
  private func dragged(_ ids: [String]) -> [HotlineServerNewsItem] {
    let dragged = Set(ids)
    let moving = dragged.isSubset(of: self.selection) ? self.selection : dragged
    return self.browser.rows(moving).compactMap(\.item)
  }

  /// Puts what's in a category, or at the top for 0, in order by name.
  private func sort(_ parent: Int64) {
    Task {
      do {
        try await self.host.sortNewsItems(in: parent)
      } catch {
        self.problem = ("The news couldn't be sorted", error.localizedDescription)
      }
      await self.browser.reload(self.host)
    }
  }

  private func checkFeeds(_ topic: HotlineServerNewsItem) {
    Task {
      do {
        try await self.host.checkNewsFeeds(in: topic.id)
      } catch {
        self.problem = ("A feed in “\(topic.name)” couldn't be checked", error.localizedDescription)
      }
      await self.browser.reload(self.host)
    }
  }

  // MARK: - Deleting

  private func askToDelete(_ ids: Set<String>) {
    let rows = self.browser.rows(ids)
    guard !rows.isEmpty else {
      NSSound.beep()
      return
    }
    self.deleting = rows
  }

  private var deleteTitle: String {
    guard self.deleting.count == 1, let row = self.deleting.first else {
      return "Delete \(self.deleting.count) items?"
    }
    if let item = row.item {
      return "Delete the \(item.kind == .bundle ? "category" : "topic") “\(item.name)”?"
    }
    return "Delete “\(row.article?.article.titleText ?? "")”?"
  }

  private var deleteMessage: String {
    guard self.deleting.count == 1, let row = self.deleting.first else {
      return "What's in them is deleted too. This can't be undone."
    }
    if let item = row.item {
      return item.kind == .bundle ? "Everything in it is deleted too. This can't be undone." : "Its articles are deleted too. This can't be undone."
    }
    return "Its replies are deleted too. This can't be undone."
  }

  /// A category or topic, deleted from its settings, with everything in it.
  private func delete(_ item: HotlineServerNewsItem) {
    Task {
      do {
        try await self.host.deleteNewsItems([item])
      } catch {
        self.problem = ("“\(item.name)” couldn't be deleted", error.localizedDescription)
      }
      self.selection.remove(HostNewsRow.itemID(item.id))
      await self.browser.reload(self.host)
    }
  }

  private func delete(_ rows: [HostNewsRow]) {
    let items = rows.compactMap(\.item)
    let articles = rows.compactMap(\.articlePlace)
    Task {
      do {
        // Articles first, as they may be in a topic that goes after.
        if !articles.isEmpty {
          try await self.host.deleteNewsArticles(articles)
        }
        if !items.isEmpty {
          try await self.host.deleteNewsItems(items)
        }
      } catch {
        self.problem = ("Not everything could be deleted", error.localizedDescription)
      }
      self.selection.subtract(rows.map(\.id))
      await self.browser.reload(self.host)
    }
  }
}

// MARK: - Rows

/// A row in the News page's browser: a category or topic, or an article in a topic, how far in it
/// is, and whether there's more under it, and that's open.
struct HostNewsRow: Identifiable, Equatable {
  enum Content: Equatable {
    case item(HotlineServerNewsItem)
    case article(HotlineServerNewsArticle, topic: HotlineServerNewsItem)
  }

  let content: Content
  let depth: Int
  let opens: Bool
  let isOpen: Bool

  var id: String {
    switch self.content {
    case .item(let item):
      Self.itemID(item.id)
    case .article(let article, let topic):
      "a\(topic.id).\(article.number)"
    }
  }

  static func itemID(_ id: Int64) -> String {
    "i\(id)"
  }

  var item: HotlineServerNewsItem? {
    if case .item(let item) = self.content {
      return item
    }
    return nil
  }

  var article: (topic: HotlineServerNewsItem, article: HotlineServerNewsArticle)? {
    if case .article(let article, let topic) = self.content {
      return (topic, article)
    }
    return nil
  }

  var articlePlace: (topic: Int64, number: Int64)? {
    self.article.map { ($0.topic.id, $0.article.number) }
  }
}

/// Where something dragged onto a row goes: before it, after it, or into it, for a category.
enum HostNewsDropPlace: Equatable {
  case before
  case after
  case into
}

/// A category, by the names on the way to it, its own last, as Move To lists them.
struct HostNewsPlace: Identifiable, Equatable {
  let id: Int64
  let path: [String]
}

/// What the News page's browser shows, read from the database a level at a time as each is
/// opened: what's at the top, what's in each open category, each open topic's articles, and every
/// category, for moving things into, as rows.
@MainActor @Observable
final class HostNewsBrowser {
  private(set) var items: [Int64: [HotlineServerNewsItem]] = [:]
  private(set) var articles: [Int64: [HotlineServerNewsArticle]] = [:]
  /// What's open, by its row's id.
  private(set) var expanded: Set<String> = []
  /// Every category, by the names on the way to it, for moving things into.
  private(set) var categories: [HostNewsPlace] = []
  /// For each topic shown with a feed that couldn't be checked, or waits for you to check it, the
  /// first such feed, and why, as its row's help says it.
  private(set) var feedProblems: [Int64: String] = [:]
  private(set) var isLoaded = false
  private(set) var rows: [HostNewsRow] = []

  /// Reads what's at the top, and in everything open, down from it, as it all is now, and every
  /// category.
  func reload(_ host: ServerHost) async {
    let top = await host.newsItems(in: 0)
    var items: [Int64: [HotlineServerNewsItem]] = [0: top]
    var articles: [Int64: [HotlineServerNewsArticle]] = [:]
    var open = top
    while let item = open.popLast() {
      guard self.expanded.contains(HostNewsRow.itemID(item.id)) else {
        continue
      }
      if item.kind == .bundle {
        let inside = await host.newsItems(in: item.id)
        items[item.id] = inside
        open.append(contentsOf: inside)
      } else {
        articles[item.id] = await host.newsArticles(in: item.id)
      }
    }
    var feedProblems: [Int64: String] = [:]
    for topic in items.values.joined() where topic.hasFeedProblem {
      if let feed = await host.newsFeeds(for: topic.id).first(where: { $0.isPaused || $0.problem != nil }) {
        let name = feed.title ?? feed.url.host() ?? feed.url.absoluteString
        feedProblems[topic.id] = feed.isPaused ? "\(name) is paused until you check it, since it came from a backup." : "\(name): \(feed.problem ?? "")"
      }
    }
    self.items = items
    self.articles = articles
    self.feedProblems = feedProblems
    self.categories = await host.newsCategories().map { HostNewsPlace(id: $0.id, path: $0.path) }
    self.isLoaded = true
    self.refreshRows()
  }

  /// Opens a row, to show what's in it once it's been read.
  func open(_ id: String) {
    self.expanded.insert(id)
    self.refreshRows()
  }

  /// Opens or closes a row, reading what's in it as it opens.
  func toggle(_ row: HostNewsRow, host: ServerHost) async {
    guard !self.expanded.contains(row.id) else {
      self.expanded.remove(row.id)
      self.refreshRows()
      return
    }
    if let item = row.item {
      if item.kind == .bundle {
        self.items[item.id] = await host.newsItems(in: item.id)
      } else {
        self.articles[item.id] = await host.newsArticles(in: item.id)
      }
    }
    self.open(row.id)
  }

  func row(_ id: String) -> HostNewsRow? {
    self.rows.first { $0.id == id }
  }

  func rows(_ ids: Set<String>) -> [HostNewsRow] {
    self.rows.filter { ids.contains($0.id) }
  }

  /// The category something made goes in, for what's selected, as `newPlace(in:)` has it.
  func placeForNew(in selection: Set<String>) -> Int64 {
    self.newPlace(in: selection).parent
  }

  /// Where something made goes, for what's selected: in one category, after what's in it, just
  /// after one topic, or an article's topic, and otherwise after everything at the top.
  func newPlace(in selection: Set<String>) -> (parent: Int64, index: Int?) {
    guard selection.count == 1, let id = selection.first, let row = self.row(id) else {
      return (0, nil)
    }
    let beside: HotlineServerNewsItem
    switch row.content {
    case .item(let item) where item.kind == .bundle:
      return (item.id, nil)
    case .item(let item):
      beside = item
    case .article(_, let topic):
      beside = topic
    }
    let index = (self.items[beside.parent] ?? []).firstIndex { $0.id == beside.id }
    return (beside.parent, index.map { $0 + 1 })
  }

  /// Where what's being moved goes, dropped `place` on `row`: into a category, after what's in it,
  /// or first in one that's open, dropped just under it, and otherwise beside the row, before or
  /// after it, at its place among what's there that isn't being moved. On an article, it goes
  /// after the article's topic. Nil where it can't go: into itself, or what's in it.
  func destination(of moving: [HotlineServerNewsItem], dropped place: HostNewsDropPlace, on row: HostNewsRow) -> (parent: Int64, index: Int?)? {
    let target: HotlineServerNewsItem
    var place = place
    switch row.content {
    case .item(let item):
      target = item
    case .article(_, let topic):
      target = topic
      place = .after
    }
    let parent: Int64
    var index: Int?
    if target.kind == .bundle, place == .into {
      parent = target.id
    } else if target.kind == .bundle, place == .after, row.item != nil, row.opens, row.isOpen {
      parent = target.id
      index = 0
    } else {
      parent = target.parent
      let movingIDs = Set(moving.map(\.id))
      let beside = self.items[parent] ?? []
      guard let at = beside.firstIndex(where: { $0.id == target.id }) else {
        return nil
      }
      let staying = beside[..<at].filter { !movingIDs.contains($0.id) }.count
      index = staying + (place == .after && !movingIDs.contains(target.id) ? 1 : 0)
    }
    guard !moving.contains(where: { self.category(parent, isWithin: $0) }) else {
      return nil
    }
    return (parent, index)
  }

  /// The place after everything in a category, or at the top for 0, that isn't being moved.
  func endIndex(in parent: Int64, moving: [HotlineServerNewsItem]) -> Int {
    let movingIDs = Set(moving.map(\.id))
    return (self.items[parent] ?? []).filter { !movingIDs.contains($0.id) }.count
  }

  /// Whether a category is `item`, or in it, by the names on the way to each.
  func category(_ id: Int64, isWithin item: HotlineServerNewsItem) -> Bool {
    guard item.kind == .bundle else {
      return false
    }
    guard id != item.id else {
      return true
    }
    guard let outer = self.categories.first(where: { $0.id == item.id })?.path,
          let inner = self.categories.first(where: { $0.id == id })?.path else {
      return false
    }
    return inner.count > outer.count && Array(inner.prefix(outer.count)) == outer
  }

  /// The rows: what's at the top, and what's in each open one, under it, with a topic's newest
  /// threads first, as the server window lists them, and each article's replies under it, in the
  /// order they were posted.
  private func refreshRows() {
    var rows: [HostNewsRow] = []
    func addItems(in parent: Int64, depth: Int) {
      for item in self.items[parent] ?? [] {
        let id = HostNewsRow.itemID(item.id)
        let isOpen = self.expanded.contains(id)
        rows.append(HostNewsRow(content: .item(item), depth: depth, opens: item.count > 0, isOpen: isOpen))
        guard isOpen else {
          continue
        }
        if item.kind == .bundle {
          addItems(in: item.id, depth: depth + 1)
        } else {
          addArticles(of: item, depth: depth + 1)
        }
      }
    }
    func addArticles(of topic: HotlineServerNewsItem, depth: Int) {
      let all = (self.articles[topic.id] ?? []).sorted { $0.number < $1.number }
      let numbers = Set(all.map(\.number))
      var replies: [Int64: [HotlineServerNewsArticle]] = [:]
      var threads: [HotlineServerNewsArticle] = []
      for article in all {
        if article.parent != 0, article.parent < article.number, numbers.contains(article.parent) {
          replies[article.parent, default: []].append(article)
        } else {
          threads.append(article)
        }
      }
      func addArticle(_ article: HotlineServerNewsArticle, depth: Int) {
        let under = replies[article.number] ?? []
        let row = HostNewsRow(content: .article(article, topic: topic), depth: depth, opens: !under.isEmpty, isOpen: false)
        let isOpen = self.expanded.contains(row.id)
        rows.append(HostNewsRow(content: row.content, depth: depth, opens: row.opens, isOpen: isOpen))
        guard isOpen else {
          return
        }
        for reply in under {
          addArticle(reply, depth: depth + 1)
        }
      }
      for thread in threads.reversed() {
        addArticle(thread, depth: depth)
      }
    }
    addItems(in: 0, depth: 0)
    self.rows = rows
  }
}

/// A row in the News page's browser, drawn as the server window's news are: further in for each
/// level, with a chevron for what opens, the category or topic icon, its name, and on the right,
/// how much is in it, or for an article, who posted it beside its title, and when. What's dragged
/// over it goes before or after it, by which half it's over, shown with a line where it'll go, or
/// for a category, into it, over its middle, shown by the row lighting up. Renaming, its name's a
/// field.
private struct HostNewsRowView: View {
  let row: HostNewsRow
  /// Why a feed of a topic needs looking at, when one does.
  let feedProblem: String?
  let isRenaming: Bool
  @Binding var name: String
  let toggle: () -> Void
  let finishRenaming: () -> Void
  let cancelRenaming: () -> Void
  let drop: ([String], HostNewsDropPlace) -> Void

  /// Where what's being dragged over it would go.
  @State private var dropPlace: HostNewsDropPlace?

  /// How far in each level is, as the server window has it.
  private static let indent: CGFloat = 15

  var body: some View {
    HStack(alignment: .center, spacing: 0) {
      Spacer()
        .frame(width: CGFloat(self.row.depth) * Self.indent)
      if self.row.opens {
        Button(action: self.toggle) {
          Text(Image(systemName: self.row.isOpen ? "chevron.down" : "chevron.right"))
            .fontWeight(.semibold)
            .font(.system(size: 10))
            .foregroundStyle(.serverDisclosure)
        }
        .buttonStyle(.plain)
        .frame(width: 10)
        .padding(.trailing, Self.indent - 10)
        .accessibilityLabel(self.row.isOpen ? "Close" : "Open")
      } else {
        Spacer()
          .frame(width: Self.indent)
      }
      switch self.row.content {
      case .item(let item):
        Image(item.kind == .bundle ? "News Bundle" : "News Category")
          .resizable()
          .frame(width: 16, height: 16)
          .padding(.trailing, 6)
          .accessibilityHidden(true)
        if self.isRenaming {
          HostNewsNameField(name: self.$name, finish: self.finishRenaming, cancel: self.cancelRenaming)
        } else {
          Text(item.name)
            .fontWeight(.semibold)
            .lineLimit(1)
            .truncationMode(.tail)
        }
        Spacer(minLength: 8)
        if item.hasFeed {
          HostNewsFeedsLabel(feeds: item.feeds, problem: item.hasFeedProblem ? self.feedProblem ?? "A feed needs looking at." : nil)
            .padding(.trailing, 10)
        } else if item.onlyAdminsStartThreads {
          // Its feeds say it otherwise, as only admins start threads beside them.
          HStack(spacing: 4) {
            Image(systemName: "megaphone")
              .font(.caption)
              .accessibilityHidden(true)
            Text("Admins start threads")
          }
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .fixedSize()
          .padding(.trailing, 10)
          .help("Only admins start threads here. Others can reply.")
        }
        if item.count > 0 {
          Text(item.count, format: .number)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .help(item.kind == .bundle ? Text("^[\(item.count) Item](inflect: true)") : Text("^[\(item.count) Article](inflect: true)"))
        }
      case .article(let article, _):
        Text(article.titleText)
          .lineLimit(1)
          .truncationMode(.tail)
        Text(article.poster)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .padding(.leading, 8)
        Spacer(minLength: 8)
        Text(NewsItemView.relativeDateFormatter.localizedString(for: article.posted, relativeTo: .now))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .help(article.posted.formatted(date: .long, time: .shortened))
      }
    }
    .padding(.trailing, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(.rect)
    .background {
      if self.dropPlace == .into {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
          .fill(Color.accentColor.opacity(0.18))
      }
    }
    .overlay(alignment: self.dropPlace == .before ? .top : .bottom) {
      if let place = self.dropPlace, place != .into, self.row.item != nil {
        HostNewsInsertionLine()
          .padding(.leading, self.lineIndent(for: place))
      }
    }
    .modifier(HostNewsDrag(id: self.row.item == nil ? nil : self.row.id))
    .dropDestination(for: String.self) { ids, session in
      let place = self.place(at: session.location, in: session.size)
      self.dropPlace = nil
      self.drop(ids, place)
    }
    .onDropSessionUpdated { session in
      switch session.phase {
      case .entering, .active:
        self.dropPlace = self.place(at: session.location, in: session.size)
      default:
        self.dropPlace = nil
      }
    }
  }

  /// Where something dropped at `location` goes: over a category's top or bottom quarter, before
  /// or after it, and over its middle, into it; over any other row's top or bottom half, before or
  /// after it; and over an article, after its topic.
  private func place(at location: CGPoint, in size: CGSize) -> HostNewsDropPlace {
    guard let item = self.row.item else {
      return .after
    }
    let fraction = location.y / max(size.height, 1)
    if item.kind == .bundle {
      return fraction < 0.25 ? .before : fraction > 0.75 ? .after : .into
    }
    return fraction < 0.5 ? .before : .after
  }

  /// How far in the line where it'll go starts: at the level it'll be at, under where an icon
  /// there starts, which for under an open category is the first thing in it.
  private func lineIndent(for place: HostNewsDropPlace) -> CGFloat {
    let goesInside = place == .after && self.row.item?.kind == .bundle && self.row.opens && self.row.isOpen
    return CGFloat(self.row.depth + (goesInside ? 1 : 0)) * Self.indent + Self.indent
  }
}

/// How many feeds a topic's articles come from, as its row says it, "2 feeds", by the symbol for
/// them, or in orange, by a warning, when one couldn't be checked, or waits for you to check it,
/// with why in its help.
private struct HostNewsFeedsLabel: View {
  let feeds: Int
  let problem: String?

  var body: some View {
    let count = self.feeds == 1 ? "1 feed" : "\(self.feeds.formatted()) feeds"
    HStack(spacing: 4) {
      Image(systemName: self.problem == nil ? "dot.radiowaves.up.forward" : "exclamationmark.triangle.fill")
        .font(.caption)
        .accessibilityHidden(true)
      Text(count)
    }
    .foregroundStyle(self.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
    .lineLimit(1)
    .fixedSize()
    .help(self.problem ?? (self.feeds == 1 ? "Its articles come from a feed" : "Its articles come from \(self.feeds.formatted()) feeds"))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(self.problem.map { "\(count). \($0)" } ?? count)
  }
}

/// Where something dragged will go, between rows: a line, from a ring at its start, as the Finder
/// draws it.
private struct HostNewsInsertionLine: View {
  var body: some View {
    HStack(spacing: 0) {
      Circle()
        .strokeBorder(Color.accentColor, lineWidth: 2)
        .frame(width: 7, height: 7)
      Rectangle()
        .fill(Color.accentColor)
        .frame(height: 2)
    }
    .frame(height: 7)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// A category's or topic's row, dragged by its id, to move it. Articles stay in their topics.
private struct HostNewsDrag: ViewModifier {
  let id: String?

  func body(content: Content) -> some View {
    if let id = self.id {
      content.draggable(id)
    } else {
      content
    }
  }
}

/// A category's or topic's name, as it's renamed where it's shown: all of it selected, given with
/// Return, or by clicking away, and left as it was with Escape.
private struct HostNewsNameField: View {
  @Binding var name: String
  let finish: () -> Void
  let cancel: () -> Void

  @FocusState private var focused: Bool

  var body: some View {
    TextField("Name", text: self.$name)
      .textFieldStyle(.roundedBorder)
      .focused(self.$focused)
      .onSubmit(self.finish)
      .onExitCommand(perform: self.cancel)
      .onChange(of: self.focused) { _, focused in
        if !focused {
          self.finish()
        }
      }
      .onAppear {
        // Once the key press that started it, Return, is done with, as the list has the keys.
        DispatchQueue.main.async {
          self.focused = true
        }
      }
  }
}
#endif
