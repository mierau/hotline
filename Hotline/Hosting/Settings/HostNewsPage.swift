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
  /// The list's frame in the window, from which where something's dragged over it is found.
  @State private var listFrame: CGRect = .zero
  /// A closed category something's held over, opening.
  @State private var springLoading: Task<Void, Never>?
  /// Presses on categories and topics, held until they're clicks, which go on to the list, or drags,
  /// which start there, as the Files list's are, and a click on what's selected's name, which
  /// renames it.
  @State private var dragOut = HostNewsDragOut()

  /// Your server's news, or with what's open in it, and what's being renamed, as a test has it.
  init(host: ServerHost, browser: HostNewsBrowser? = nil, renaming: HotlineServerNewsItem? = nil) {
    self.host = host
    self._browser = State(initialValue: browser ?? HostNewsBrowser())
    self._renaming = State(initialValue: renaming.map { HostNewsRow.itemID($0.id) })
    self._name = State(initialValue: renaming?.name ?? "")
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
  /// are. Something dropped by a row goes before or after it, or into it, for a category, and below
  /// them all, after everything at the top, as a line, or the category lit up, shows while it's
  /// dragged.
  private var list: some View {
    List(selection: self.$selection) {
      ForEach(self.browser.rows) { row in
        HostNewsRowView(
          row: row, feedProblem: row.item.flatMap { self.browser.feedProblems[$0.id] }, isRenaming: self.renaming == row.id,
          name: self.$name, browser: self.browser
        ) {
          self.toggle(row)
        } finishRenaming: {
          self.finishRenaming(row)
        } cancelRenaming: {
          self.renaming = nil
        }
        .tag(row.id)
        // Without lines between them, as an outline in the Finder and the server window has.
        .listRowSeparator(.hidden)
      }
    }
    .listStyle(.plain)
    // Room above the first row and below the last, inside the card's rounded corners, which rows
    // scroll through. Content margins don't move this list's rows.
    .safeAreaInset(edge: .top, spacing: 0) {
      Color.clear
        .frame(height: 6)
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      Color.clear
        .frame(height: 6)
    }
    .scrollContentBackground(.hidden)
    .background(.serverSurface(.post))
    .background(HostNewsDragAnchor(dragOut: self.dragOut))
    .clipShape(.rect(cornerRadius: 12))
    .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)
    .overlay {
      if self.browser.isLoaded, self.browser.rows.isEmpty {
        Text("No topics yet")
          .foregroundStyle(.secondary)
      }
    }
    // Where something dragged over the list will go, drawn over all of it, so it's just where that
    // is, between rows, whichever it's over.
    .overlay(alignment: .topLeading) {
      HostNewsDropMark(target: self.browser.drop, list: self.listFrame)
    }
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
      self.listFrame = frame
      self.dragOut.anchorFrame = frame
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
    // What's dragged over the list goes by the row it's over, found by where each row is, so the
    // space between two goes with the nearer, and below them all, after everything at the top.
    .dropDestination(for: String.self) { ids, session in
      self.drop(ids, at: self.inWindow(session.location))
    }
    .onDropSessionUpdated { session in
      switch session.phase {
      case .entering, .active:
        if self.dragOut.dragging.isEmpty {
          self.browser.dragEnded()
        } else {
          self.browser.dragOver(self.inWindow(session.location), moving: self.dragged(self.dragOut.dragging))
        }
      default:
        self.browser.dragEnded()
      }
    }
    // A move, where it can go, and nothing where it can't, or for anything not from the list.
    .dropConfiguration { session in
      let fits = !self.dragOut.dragging.isEmpty
        && self.browser.target(at: self.inWindow(session.location), moving: self.dragged(self.dragOut.dragging)) != nil
      return DropConfiguration(operation: fits ? .move : .forbidden)
    }
    .onChange(of: self.browser.drop) { _, drop in
      self.springLoad(drop)
    }
    // Presses on categories and topics are held until they're clicks or drags, as the Files
    // list's are, and a click on the name of what was all that was selected renames it.
    .onAppear {
      self.dragOut.browser = self.browser
      self.dragOut.selection = {
        self.selection
      }
      self.dragOut.select = { ids in
        self.selection = ids
      }
      self.dragOut.isRenaming = { id in
        self.renaming == id
      }
      self.dragOut.rename = { id in
        if self.renaming == nil, let row = self.browser.row(id) {
          self.startRenaming(row)
        }
      }
    }
    .onDisappear {
      self.dragOut.cancelRename()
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

  /// What's dropped at a point in the window, moved where the row it's by says: before or after it,
  /// or into it, for a category, or below them all, after everything at the top. Into itself, or
  /// what's in it, it goes nowhere.
  private func drop(_ ids: [String], at point: CGPoint) {
    self.browser.dragEnded()
    let items = self.dragged(ids)
    guard !items.isEmpty else {
      return
    }
    let (row, place) = self.browser.dropPlace(at: point)
    guard let row else {
      self.move(items, into: 0, at: self.browser.endIndex(in: 0, moving: items))
      return
    }
    guard let destination = self.browser.destination(of: items, dropped: place, on: row) else {
      NSSound.beep()
      return
    }
    self.move(items, into: destination.parent, at: destination.index)
  }

  /// A point in the list, in the window, as the rows say where they are.
  private func inWindow(_ point: CGPoint) -> CGPoint {
    CGPoint(x: self.listFrame.minX + point.x, y: self.listFrame.minY + point.y)
  }

  /// A closed category something's held over a moment opens, to drop into what's in it, as the
  /// Finder's list does.
  private func springLoad(_ drop: HostNewsDropTarget?) {
    self.springLoading?.cancel()
    self.springLoading = nil
    guard let drop, drop.place == .into, let id = drop.row, let row = self.browser.row(id), row.opens, !row.isOpen else {
      return
    }
    self.springLoading = Task {
      try? await Task.sleep(for: .seconds(0.8))
      guard !Task.isCancelled, self.browser.drop?.row == id, let row = self.browser.row(id), !row.isOpen else {
        return
      }
      await self.browser.toggle(row, host: self.host)
    }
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

  /// How far in each level is, as the server window has it.
  static let indent: CGFloat = 15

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

/// Where something dragged over the news would go: by the row it's over, or for nil, below them
/// all, after everything at the top, and how the list shows that, in the window: a line, where
/// it'll go, from where it'll start, or a category lit up, to go into it, unless where that is
/// isn't shown.
struct HostNewsDropTarget: Equatable {
  enum Mark: Equatable {
    /// A line across, at `y`, from `x`.
    case line(y: CGFloat, x: CGFloat)
    /// A row lit up, from `top` to `bottom`.
    case row(top: CGFloat, bottom: CGFloat)
  }

  let row: String?
  let place: HostNewsDropPlace
  let mark: Mark?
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
  /// Where each row shown is in the window, by its id, as each says, for what's dragged over the
  /// list to be found by. Kept where keeping it doesn't draw the page again, as it changes as the
  /// list scrolls.
  @ObservationIgnored var frames: [String: CGRect] = [:]
  /// Where each category's and topic's name is, by its row's id, for a click on it to rename it.
  @ObservationIgnored var nameFrames: [String: CGRect] = [:]
  /// Where each row's arrow is, by its row's id, which a press on opens or closes it, and nothing
  /// else.
  @ObservationIgnored var arrowFrames: [String: CGRect] = [:]
  /// Where what's being dragged over the list would go, as the list shows it.
  private(set) var drop: HostNewsDropTarget?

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

  // MARK: Dragging

  /// What a point in the window is over, for something dropped there: the row, and whether it goes
  /// before or after it, by which half it's over, or for a category, into it, over its middle
  /// half; or below every row, nothing, which is after everything at the top. Each row reaches
  /// halfway to the next, so the space between two goes with the nearer.
  func dropPlace(at point: CGPoint) -> (row: HostNewsRow?, place: HostNewsDropPlace) {
    let shown = self.rows.indices.filter { self.frames[self.rows[$0].id] != nil }
    guard let last = shown.last, let lastEdges = self.edges(of: last) else {
      return (nil, .after)
    }
    if point.y >= lastEdges.bottom {
      return last == self.rows.count - 1 ? (nil, .after) : (self.rows[last], .after)
    }
    guard let index = shown.first(where: { (self.edges(of: $0)?.bottom ?? -.infinity) > point.y }), let edges = self.edges(of: index) else {
      return (nil, .after)
    }
    let row = self.rows[index]
    let fraction = (point.y - edges.top) / max(edges.bottom - edges.top, 1)
    if row.item?.kind == .bundle {
      return (row, fraction < 0.25 ? .before : fraction > 0.75 ? .after : .into)
    }
    return (row, fraction < 0.5 ? .before : .after)
  }

  /// The row a press at a point in the window is on, each reaching halfway to the rows around it,
  /// unless it's on a row's arrow, which is the arrow's, or below them all.
  func row(at point: CGPoint) -> HostNewsRow? {
    guard !self.arrowFrames.values.contains(where: { $0.insetBy(dx: -3, dy: -3).contains(point) }) else {
      return nil
    }
    for index in self.rows.indices {
      guard let frame = self.frames[self.rows[index].id], let edges = self.edges(of: index) else {
        continue
      }
      if point.y >= edges.top, point.y < edges.bottom, point.x >= frame.minX - 10, point.x < frame.maxX + 10 {
        return self.rows[index]
      }
    }
    return nil
  }

  /// Where what's being moved would go, dragged to a point in the window, and how that's shown, or
  /// nil, where it can't go: into itself, or what's in it.
  func target(at point: CGPoint, moving: [HotlineServerNewsItem]) -> HostNewsDropTarget? {
    let (row, place) = self.dropPlace(at: point)
    guard let row else {
      return HostNewsDropTarget(row: nil, place: .after, mark: self.lineUnder(self.rows.count - 1, depth: 0))
    }
    guard self.destination(of: moving, dropped: place, on: row) != nil else {
      return nil
    }
    return HostNewsDropTarget(row: row.id, place: place, mark: self.mark(for: row, place: place))
  }

  /// Shows where what's being moved would go, dragged to a point in the window, or nothing, where
  /// it can't go.
  func dragOver(_ point: CGPoint, moving: [HotlineServerNewsItem]) {
    let target = self.target(at: point, moving: moving)
    if self.drop != target {
      self.drop = target
    }
  }

  /// Stops showing where something would go, as it's dropped, or dragged away.
  func dragEnded() {
    if self.drop != nil {
      self.drop = nil
    }
  }

  /// Where it's shown that something dropped by a row goes: over it, for before; for after, under
  /// what's shown opened under it, or for an open category, just under it, as first in it; or the
  /// row lit up, for into it. By an article, it's after its topic, and all that's shown under it.
  /// Each line starts as far in as what's dropped will be.
  private func mark(for row: HostNewsRow, place: HostNewsDropPlace) -> HostNewsDropTarget.Mark? {
    guard let index = self.rows.firstIndex(where: { $0.id == row.id }) else {
      return nil
    }
    switch row.content {
    case .article(_, let topic):
      guard let topicIndex = self.rows[..<index].lastIndex(where: { $0.item?.id == topic.id }) else {
        return nil
      }
      return self.lineUnder(self.lastIndex(under: topicIndex), depth: self.rows[topicIndex].depth)
    case .item(let item):
      switch place {
      case .before:
        guard let edges = self.edges(of: index), let x = self.lineStart(depth: row.depth) else {
          return nil
        }
        return .line(y: edges.top, x: x)
      case .after where item.kind == .bundle && row.opens && row.isOpen:
        return self.lineUnder(index, depth: row.depth + 1)
      case .after:
        return self.lineUnder(self.lastIndex(under: index), depth: row.depth)
      case .into:
        guard let edges = self.edges(of: index) else {
          return nil
        }
        return .row(top: edges.top, bottom: edges.bottom)
      }
    }
  }

  /// A line under a row, from as far in as `depth`.
  private func lineUnder(_ index: Int, depth: Int) -> HostNewsDropTarget.Mark? {
    guard index >= 0, let edges = self.edges(of: index), let x = self.lineStart(depth: depth) else {
      return nil
    }
    return .line(y: edges.bottom, x: x)
  }

  /// Where something at a depth starts, in the window: where its icon would be.
  private func lineStart(depth: Int) -> CGFloat? {
    self.frames.values.first.map { $0.minX + CGFloat(depth + 1) * HostNewsRow.indent }
  }

  /// The last row in what's shown under a row, opened, or the row itself.
  private func lastIndex(under index: Int) -> Int {
    var last = index
    while last + 1 < self.rows.count, self.rows[last + 1].depth > self.rows[index].depth {
      last += 1
    }
    return last
  }

  /// Where a row shown starts and ends, in the window: halfway to the rows around it, where they're
  /// shown, or as far from it as the rows shown are from each other, at the ends.
  private func edges(of index: Int) -> (top: CGFloat, bottom: CGFloat)? {
    guard self.rows.indices.contains(index), let frame = self.frames[self.rows[index].id] else {
      return nil
    }
    let above = index > 0 ? self.frames[self.rows[index - 1].id] : nil
    let below = index + 1 < self.rows.count ? self.frames[self.rows[index + 1].id] : nil
    return (
      above.map { ($0.maxY + frame.minY) / 2 } ?? frame.minY - self.halfGap,
      below.map { (frame.maxY + $0.minY) / 2 } ?? frame.maxY + self.halfGap
    )
  }

  /// Half the space between rows shown one after another, or a little, with none.
  private var halfGap: CGFloat {
    for index in self.rows.indices.dropLast() {
      if let frame = self.frames[self.rows[index].id], let next = self.frames[self.rows[index + 1].id] {
        return max(0, next.minY - frame.maxY) / 2
      }
    }
    return 2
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
/// how much is in it, or for an article, who posted it beside its title, and when. It says where
/// it is, for what's dragged over the list to be found by, and where its name is, for a click on
/// it to rename it. Renaming, its name's a field.
private struct HostNewsRowView: View {
  let row: HostNewsRow
  /// Why a feed of a topic needs looking at, when one does.
  let feedProblem: String?
  let isRenaming: Bool
  @Binding var name: String
  let browser: HostNewsBrowser
  let toggle: () -> Void
  let finishRenaming: () -> Void
  let cancelRenaming: () -> Void

  private static let indent = HostNewsRow.indent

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
        .modifier(HostNewsRowPlace(id: self.row.id, browser: self.browser, places: \.arrowFrames))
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
            .modifier(HostNewsRowPlace(id: self.row.id, browser: self.browser, places: \.nameFrames))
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
    .modifier(HostNewsRowPlace(id: self.row.id, browser: self.browser, places: \.frames))
  }
}

/// Where a row, or its name or arrow, is in the window, kept by the browser, by the row's id, while
/// it's shown.
private struct HostNewsRowPlace: ViewModifier {
  let id: String
  let browser: HostNewsBrowser
  let places: ReferenceWritableKeyPath<HostNewsBrowser, [String: CGRect]>

  /// Where it was last, to say again when it's shown again in the same place, which isn't a change
  /// to be told of.
  @State private var last = LastFrame()

  final class LastFrame {
    var frame: CGRect?
  }

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
        self.last.frame = frame
        self.browser[keyPath: self.places][self.id] = frame
      }
      .onAppear {
        if let frame = self.last.frame {
          self.browser[keyPath: self.places][self.id] = frame
        }
      }
      .onDisappear {
        self.browser[keyPath: self.places][self.id] = nil
      }
  }
}

/// Where something dragged over the list will go, drawn over it, from where the browser says that
/// is in the window: a line between rows, from a ring where what's dropped will start, or a
/// category lit up, to go into it, as the Finder shows them.
private struct HostNewsDropMark: View {
  let target: HostNewsDropTarget?
  /// The list's frame in the window.
  let list: CGRect

  var body: some View {
    Group {
      switch self.target?.mark {
      case .line(let y, let x):
        let start = x - self.list.minX - HostNewsInsertionLine.ring / 2
        HostNewsInsertionLine()
          .frame(width: max(0, self.list.width - start - 10))
          .offset(x: start, y: y - self.list.minY - HostNewsInsertionLine.ring / 2)
      case .row(let top, let bottom):
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .fill(Color.accentColor.opacity(0.12))
          .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .strokeBorder(Color.accentColor, lineWidth: 2)
          }
          .frame(width: max(0, self.list.width - 12), height: max(0, bottom - top))
          .offset(x: 6, y: top - self.list.minY)
      case nil:
        EmptyView()
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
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
  /// How wide the ring it starts from is.
  static let ring: CGFloat = 7

  var body: some View {
    HStack(spacing: 0) {
      Circle()
        .strokeBorder(Color.accentColor, lineWidth: 2)
        .frame(width: Self.ring, height: Self.ring)
      Rectangle()
        .fill(Color.accentColor)
        .frame(height: 2)
    }
    .frame(height: Self.ring)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// Presses on categories and topics in the News page's list, as the Files list has them: one is
/// selected at once, as the Finder does, and held until it's a click, which goes on to the list as
/// if it hadn't been held, or a drag, which starts here, with each row's icon and name where its row
/// shows them, so what's dragged stays under the pointer where it was pressed. The list never has a
/// press that becomes a drag, so it can't take one for selecting rows. A click on the name of what
/// was all that was selected renames it, a moment later, once it's not the first click of a double
/// click, as in the Finder. Presses with a key held, on an arrow, an article or a name being renamed,
/// or below the rows, go on as they are.
@MainActor
final class HostNewsDragOut: NSObject {
  /// What's shown, and where.
  weak var browser: HostNewsBrowser?
  /// What's selected, and selecting.
  var selection: () -> Set<String> = { [] }
  var select: (Set<String>) -> Void = { _ in }
  /// Whether a row's being renamed, where presses are its field's.
  var isRenaming: (String) -> Bool = { _ in false }
  /// Starts renaming a row, by its id.
  var rename: (String) -> Void = { _ in }
  /// How long the second click of a double click can take, as a test can say.
  var doubleClickInterval: TimeInterval = NSEvent.doubleClickInterval

  /// The view under the list that drags start from, and where it is in the window, to match a
  /// press's place up with the rows'.
  weak var anchor: HostNewsDragAnchorView?
  var anchorFrame: CGRect = .zero

  /// The rows being dragged now, by their ids, from when the drag starts until it ends, wherever
  /// it's dropped. Empty when nothing is.
  private(set) var dragging: [String] = []

  private var monitor: Any?
  /// The press put back, for the list, which isn't to be held again.
  private var replaying = false
  /// A rename waiting to see whether its click is the first of a double click.
  private var waiting: Task<Void, Never>?

  /// How far a press moves before it's a drag, and how its icon and name are drawn.
  private static let dragDistance: CGFloat = 4
  private static let iconSize: CGFloat = 16
  private static let labelGap: CGFloat = 2
  private static let labelPadding = CGSize(width: 4, height: 1)

  /// Watching presses while the list is in a window, and not after.
  fileprivate func anchorMoved(toWindow: Bool) {
    if toWindow, self.monitor == nil {
      self.monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
        let held = MainActor.assumeIsolated {
          self?.press(event) ?? false
        }
        return held ? nil : event
      }
    } else if !toWindow {
      if let monitor = self.monitor {
        NSEvent.removeMonitor(monitor)
      }
      self.monitor = nil
      self.cancelRename()
    }
  }

  func cancelRename() {
    self.waiting?.cancel()
    self.waiting = nil
  }

  /// A press, held when it's on a category or topic, until it's a click, which is put back, press
  /// and release, ahead of anything that's come in since, for the list to have as if it had never
  /// been held, or a drag, which starts here. True when it's held, and goes no further now.
  func press(_ event: NSEvent) -> Bool {
    if self.replaying {
      self.replaying = false
      return false
    }
    self.cancelRename()
    guard event.clickCount == 1, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
          let browser = self.browser, let place = self.place(of: event), let row = browser.row(at: place), row.item != nil,
          !self.isRenaming(row.id) else {
      return false
    }
    let selected = self.selection()
    let wasAlone = selected == [row.id]
    if !selected.contains(row.id) {
      self.select([row.id])
    }
    let start = event.locationInWindow
    var release: NSEvent?
    while let next = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture, inMode: .eventTracking, dequeue: true) {
      if next.type == .leftMouseUp {
        release = next
        break
      }
      if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) >= Self.dragDistance {
        self.drag(row, from: event)
        return true
      }
    }
    if let release {
      NSApp.postEvent(release, atStart: true)
      if wasAlone, browser.nameFrames[row.id]?.contains(place) == true {
        let id = row.id
        self.waiting = Task { [weak self] in
          try? await Task.sleep(for: .seconds(self?.doubleClickInterval ?? NSEvent.doubleClickInterval))
          guard let self, !Task.isCancelled else {
            return
          }
          self.waiting = nil
          if self.selection() == [id] {
            self.rename(id)
          }
        }
      }
    }
    NSApp.postEvent(event, atStart: true)
    self.replaying = true
    return true
  }

  /// Where a press is, in the window, as the rows say where they are, if it's on the list, and not
  /// on its scroller, or anything over it.
  private func place(of event: NSEvent) -> CGPoint? {
    guard let anchor = self.anchor, let window = anchor.window, event.window === window,
          let content = window.contentView, let hit = content.superview?.hitTest(event.locationInWindow), hit.isDescendant(of: content),
          !(hit is NSScroller), !(hit.superview is NSScroller) else {
      return nil
    }
    let point = anchor.convert(event.locationInWindow, from: nil)
    guard anchor.bounds.contains(point) else {
      return nil
    }
    return CGPoint(x: self.anchorFrame.minX + point.x, y: self.anchorFrame.minY + point.y)
  }

  /// Drags what's pressed, with all that's selected, if it's selected, in the order shown, each by
  /// its icon and name, from where its row shows them, or the pressed row's, for one that's not
  /// shown, as the Finder drags them. Each says its row's id, for the list to move it.
  private func drag(_ pressed: HostNewsRow, from event: NSEvent) {
    guard let browser = self.browser, let anchor = self.anchor else {
      return
    }
    let selected = self.selection()
    let rows = selected.contains(pressed.id) ? browser.rows.filter { selected.contains($0.id) && $0.item != nil } : [pressed]
    let items = rows.compactMap { row -> NSDraggingItem? in
      guard let item = row.item, let frame = browser.frames[row.id] ?? browser.frames[pressed.id] else {
        return nil
      }
      let icon = NSDraggingImageComponent(key: .icon)
      icon.contents = NSImage(named: item.kind == .bundle ? "News Bundle" : "News Category")
      let name = Self.label(for: item.name)
      let label = NSDraggingImageComponent(key: .label)
      label.contents = name
      let size = CGSize(width: Self.iconSize + Self.labelGap + name.size.width, height: max(Self.iconSize, name.size.height))
      icon.frame = CGRect(x: 0, y: (size.height - Self.iconSize) / 2, width: Self.iconSize, height: Self.iconSize)
      label.frame = CGRect(x: Self.iconSize + Self.labelGap, y: (size.height - name.size.height) / 2, width: name.size.width, height: name.size.height)
      let dragging = NSDraggingItem(pasteboardWriter: row.id as NSString)
      // Its icon where the row's is: as far in as its level, past the arrow's room.
      let x = frame.minX + CGFloat(row.depth + 1) * HostNewsRow.indent - self.anchorFrame.minX
      dragging.draggingFrame = CGRect(x: x, y: frame.midY - self.anchorFrame.minY - size.height / 2, width: size.width, height: size.height)
      dragging.imageComponentsProvider = { [icon, label] in
        [icon, label]
      }
      return dragging
    }
    guard !items.isEmpty else {
      return
    }
    self.dragging = rows.map(\.id)
    let session = anchor.beginDraggingSession(with: items, event: event, source: self)
    session.animatesToStartingPositionsOnCancelOrFail = true
    session.draggingFormation = .none
  }

  /// Its name, white on the selection's color, as a selected row's is, with its text where the
  /// row's is, after the icon.
  private static func label(for name: String) -> NSImage {
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold),
      .foregroundColor: NSColor.alternateSelectedControlTextColor,
    ]
    let text = name as NSString
    let textSize = text.size(withAttributes: attributes)
    let padding = Self.labelPadding
    let size = CGSize(width: ceil(min(textSize.width, 300)) + 2 * padding.width, height: ceil(textSize.height) + 2 * padding.height)
    return NSImage(size: size, flipped: false) { rect in
      NSColor.selectedContentBackgroundColor.setFill()
      NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
      text.draw(with: rect.insetBy(dx: padding.width, dy: padding.height), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
      return true
    }
  }
}

extension HostNewsDragOut: NSDraggingSource {
  /// Moved, in the list, and nothing anywhere else.
  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    context == .withinApplication ? .move : []
  }

  func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    self.dragging = []
  }
}

/// Under the list, where drags out of it start from, in the same place, so a press's place can be
/// matched up with the rows', and in nothing's way, as it takes no clicks itself.
final class HostNewsDragAnchorView: NSView {
  weak var owner: HostNewsDragOut?

  override var isFlipped: Bool {
    true
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    nil
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    self.owner?.anchorMoved(toWindow: self.window != nil)
  }
}

private struct HostNewsDragAnchor: NSViewRepresentable {
  let dragOut: HostNewsDragOut

  func makeNSView(context: Context) -> HostNewsDragAnchorView {
    let view = HostNewsDragAnchorView()
    view.owner = self.dragOut
    self.dragOut.anchor = view
    return view
  }

  func updateNSView(_ view: HostNewsDragAnchorView, context: Context) {
  }

  static func dismantleNSView(_ view: HostNewsDragAnchorView, coordinator: ()) {
    view.owner?.anchorMoved(toWindow: false)
  }
}

/// A category's or topic's name, as it's renamed where it's shown: all of it selected, given with
/// Return, or by clicking away, and left as it was with Escape. Its text is where the name's was, in
/// the same weight, and the field's border is drawn around it, in the space around the row, so the
/// row doesn't grow, clear of the icon.
private struct HostNewsNameField: View {
  @Binding var name: String
  let finish: () -> Void
  let cancel: () -> Void

  @FocusState private var focused: Bool

  var body: some View {
    TextField("Name", text: self.$name)
      .textFieldStyle(.roundedBorder)
      .fontWeight(.semibold)
      .padding(.vertical, -4)
      .padding(.leading, -5)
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
