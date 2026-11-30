#if os(macOS)
import SwiftUI

// MARK: - Articles

/// An article, as the News page shows it, as a post on the board is: who posted it, and when,
/// across its top, then its title and what it says, drawn as the server window draws articles,
/// words that are hidden from everyone shown to you, with the way to delete it, with its replies.
struct HostNewsArticleSheet: View {
  let host: ServerHost
  let topic: HotlineServerNewsItem
  let article: HotlineServerNewsArticle
  let delete: () -> Void

  @Environment(\.dismiss) private var dismiss
  /// What it says, once it's read.
  @State private var text: String?
  @State private var confirmingDelete = false

  /// How far in its words are from its edges, as a post's are.
  private static let inset = NSSize(width: 20, height: 16)

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Text(self.article.poster)
          .fontWeight(.semibold)
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 8)
        Text(self.article.posted.formatted(date: .abbreviated, time: .shortened))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      .padding(.vertical, 12)
      .padding(.horizontal, Self.inset.width)
      .serverBackground(.postHeader)

      ScrollView(.vertical) {
        VStack(alignment: .leading, spacing: 8) {
          Text(self.article.titleText)
            .font(.title3.weight(.semibold))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
          if let text = self.text {
            MarkdownText(text: text, hidesWords: false)
              .frame(maxWidth: .infinity, alignment: .leading)
          } else {
            ProgressView()
              .controlSize(.small)
          }
        }
        .padding(.horizontal, Self.inset.width)
        .padding(.vertical, Self.inset.height)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .serverBackground(.post)
    .frame(width: 480, height: 380)
    .task {
      self.text = await self.host.newsArticle(in: self.topic.id, number: self.article.number)?.text ?? ""
    }
    .toolbar {
      ToolbarItem(placement: .destructiveAction) {
        Button("Delete…", role: .destructive) {
          self.confirmingDelete = true
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.dismiss()
        }
      }
    }
    .alert("Delete “\(self.article.titleText)”?", isPresented: self.$confirmingDelete) {
      Button("Delete", role: .destructive) {
        self.delete()
        self.dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Its replies are deleted too. This can't be undone.")
    }
  }
}

// MARK: - Topics and Categories

/// A topic's settings: its name, whether only admins start threads, and whether it takes posts
/// from feeds, a switch that shows them, each with how checking it last went. A feed's added in
/// the list itself: + gives a row to type a website's address in, or a feed's, which is found and
/// read as it's done with, with Return or by leaving it, and only kept once it works. So one that
/// doesn't is gone as the settings close, and those it had stay, however checking them goes.
/// Switched off, its feeds are taken away, once that's asked, keeping what came from them. Feeds
/// change as they're added and taken away, as trackers do, and switches as they're switched. The
/// name's saved with Return, or Done.
struct HostNewsTopicSheet: View {
  let host: ServerHost
  let topic: HotlineServerNewsItem
  let delete: () -> Void

  /// A row in the list: a feed the topic has, or one being added.
  enum Row: Hashable {
    case feed(Int64)
    case draft(UUID)
  }

  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var onlyAdmins: Bool
  @State private var feeds: [HotlineServerNewsFeed] = []
  /// Whether it takes posts from feeds, which shows them, as it does while it has any.
  @State private var feedsOn: Bool
  @State private var stoppingFeeds = false
  @State private var drafts: HostNewsFeedDrafts
  @State private var selection: Row?
  /// The row being typed in.
  @FocusState private var typingIn: UUID?
  /// Whether feeds are being checked now, and what checking said: what went wrong, or how many
  /// came in.
  @State private var isChecking = false
  @State private var outcome: (text: String, isProblem: Bool)?
  @State private var removing: HotlineServerNewsFeed?
  @State private var confirmingDelete = false
  @State private var problem: (title: String, reason: String)?

  /// A topic's settings, with feeds being added, as a test has them.
  init(host: ServerHost, topic: HotlineServerNewsItem, drafts: HostNewsFeedDrafts? = nil, delete: @escaping () -> Void) {
    self.host = host
    self.topic = topic
    self.delete = delete
    self._name = State(initialValue: topic.name)
    self._onlyAdmins = State(initialValue: topic.onlyAdminsStartThreads)
    self._feedsOn = State(initialValue: topic.hasFeed || !(drafts?.drafts.isEmpty ?? true))
    self._drafts = State(initialValue: drafts ?? HostNewsFeedDrafts())
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      LabeledContent("Name") {
        TextField("Name", text: self.$name)
          .labelsHidden()
          .onSubmit {
            Task {
              await self.rename()
            }
          }
      }

      // Always, while articles come from feeds.
      Toggle(isOn: Binding {
        self.onlyAdmins || !self.feeds.isEmpty
      } set: { only in
        self.setOnlyAdmins(only)
      }) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Only admins start threads")
          Text(self.feeds.isEmpty ? "Others can reply. Admins are accounts that can delete articles." : "Always, while it has feeds. Others can reply.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .disabled(!self.feeds.isEmpty)

      VStack(alignment: .leading, spacing: 8) {
        HStack(alignment: .top, spacing: 12) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Feeds")
              .font(.headline)
            Text("Automatically add posts from a blog or website to this topic by adding a link to the site or its RSS or Atom feed.")
              .font(.callout)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          Spacer(minLength: 8)
          Toggle("Feeds", isOn: Binding {
            self.feedsOn
          } set: { on in
            self.setFeeds(on)
          })
          .toggleStyle(.switch)
          .labelsHidden()
        }
        if self.feedsOn {
          self.feedList
        }
      }
    }
    .padding(20)
    .frame(width: 480)
    .task {
      await self.reload()
    }
    .toolbar {
      ToolbarItem(placement: .destructiveAction) {
        Button("Delete Topic…", role: .destructive) {
          self.confirmingDelete = true
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          Task {
            if await self.rename() {
              self.dismiss()
            }
          }
        }
      }
    }
    .alert("Stop adding posts from feeds?", isPresented: self.$stoppingFeeds) {
      Button("Stop Using Feeds", role: .destructive) {
        self.stopFeeds()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(self.feeds.count == 1 ? "Its feed is removed. What came from it stays in “\(self.topic.name)”." : "Its \(self.feeds.count) feeds are removed. What came from them stays in “\(self.topic.name)”.")
    }
    .alert("Remove this feed?", isPresented: Binding {
      self.removing != nil
    } set: { shown in
      if !shown {
        self.removing = nil
      }
    }) {
      Button("Remove", role: .destructive) {
        if let feed = self.removing {
          self.remove(feed)
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("What came from it stays in “\(self.topic.name)”.")
    }
    .alert("Delete the topic “\(self.topic.name)”?", isPresented: self.$confirmingDelete) {
      Button("Delete", role: .destructive) {
        self.delete()
        self.dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Its articles are deleted too. This can't be undone.")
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
  }

  /// Its feeds, and those being added, to add to, check and take away, while it takes posts from
  /// feeds.
  private var feedList: some View {
    VStack(alignment: .leading, spacing: 8) {
      List(selection: self.$selection) {
        ForEach(self.feeds) { feed in
          HostNewsFeedRow(feed: feed)
            .tag(Row.feed(feed.id))
            .contextMenu {
              Button("Check Now") {
                self.check(feed)
              }
              Divider()
              Button("Remove…", role: .destructive) {
                self.removing = feed
              }
            }
        }
        ForEach(self.drafts.drafts) { draft in
          HostNewsFeedDraftRow(draft: draft, address: self.drafts.binding(for: draft.id), typingIn: self.$typingIn) {
            self.add(draft.id, again: true)
          } cancel: {
            self.drafts.remove(draft.id)
          }
          .tag(Row.draft(draft.id))
        }
      }
      .listStyle(.bordered)
      .alternatingRowBackgrounds()
      .overlay {
        if self.feeds.isEmpty, self.drafts.drafts.isEmpty {
          Text("No feeds yet")
            .foregroundStyle(.secondary)
        }
      }
      .frame(height: 190)
      .onDeleteCommand(perform: self.removeSelected)
      // Found as a row's left, as with Return, and gone, with nothing typed in it.
      .onChange(of: self.typingIn) { left, _ in
        if let left {
          self.add(left, again: false)
        }
      }

      // + and −, what checking said, and the way to check them all now.
      HStack(spacing: 8) {
        HostListButtons(canRemove: self.selection != nil, add: self.startAdding, remove: self.removeSelected)
        Group {
          if self.isChecking {
            Text("Checking…")
              .foregroundStyle(.secondary)
          } else if let outcome = self.outcome {
            Text(outcome.text)
              .foregroundStyle(outcome.isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
              .lineLimit(2)
          }
        }
        .font(.callout)
        Spacer(minLength: 8)
        Button("Check Now", action: self.checkNow)
          .disabled(self.feeds.isEmpty || self.isChecking)
      }
    }
  }

  private func reload() async {
    self.feeds = await self.host.newsFeeds(for: self.topic.id)
    if !self.feeds.isEmpty {
      self.feedsOn = true
    }
    if case .feed(let id)? = self.selection, !self.feeds.contains(where: { $0.id == id }) {
      self.selection = nil
    }
  }

  /// Feeds switched on, with a row to type in, when there's nothing in the list, or off, which
  /// takes its feeds away, once that's asked, or just the rows being added, when it has none.
  private func setFeeds(_ on: Bool) {
    if on {
      self.feedsOn = true
      if self.feeds.isEmpty, self.drafts.drafts.isEmpty {
        self.startAdding()
      }
    } else if self.feeds.isEmpty {
      self.feedsOn = false
      self.drafts.removeAll()
      self.selection = nil
    } else {
      self.stoppingFeeds = true
    }
  }

  /// Takes every feed away, keeping what came from them, and switches feeds off.
  private func stopFeeds() {
    let feeds = self.feeds
    Task {
      do {
        for feed in feeds {
          try await self.host.removeNewsFeed(feed)
        }
        self.drafts.removeAll()
        self.selection = nil
        self.feedsOn = false
      } catch {
        self.problem = ("The feeds couldn't be removed", error.localizedDescription)
      }
      await self.reload()
    }
  }

  /// The name typed, given to the topic if it's changed, saying why it couldn't be, if it
  /// couldn't, and whether it was.
  @discardableResult
  private func rename() async -> Bool {
    guard self.name.trimmingCharacters(in: .whitespaces) != self.topic.name else {
      return true
    }
    do {
      self.name = try await self.host.renameNewsItem(self.topic, to: self.name).name
      return true
    } catch {
      self.problem = ("The topic couldn't be renamed", error.localizedDescription)
      return false
    }
  }

  /// Has only admins start threads, or everyone who can post, as it's switched, or says why it
  /// couldn't, putting it back.
  private func setOnlyAdmins(_ only: Bool) {
    let was = self.onlyAdmins
    self.onlyAdmins = only
    Task {
      do {
        self.onlyAdmins = try await self.host.setOnlyAdminsStartThreads(only, in: self.topic).onlyAdminsStartThreads
      } catch {
        self.onlyAdmins = was
        self.problem = ("The topic couldn't be changed", error.localizedDescription)
      }
    }
  }

  /// +: a row to type a new feed's address in, or the empty one there is, with the keys.
  private func startAdding() {
    let id = self.drafts.start()
    self.selection = .draft(id)
    // Once the row's there to take them.
    Task { @MainActor in
      self.typingIn = id
    }
  }

  /// −, or Delete: taking away what's selected. A feed's asked about first, as what came from it
  /// stays, and a row being added just goes.
  private func removeSelected() {
    switch self.selection {
    case .feed(let id)?:
      self.removing = self.feeds.first { $0.id == id }
    case .draft(let id)?:
      self.drafts.remove(id)
      self.selection = nil
    case nil:
      NSSound.beep()
    }
  }

  /// Finds the feed typed in a new row and adds it in the row's place, when it works. `again`
  /// tries what's typed even when it was just tried, as Return does.
  private func add(_ id: UUID, again: Bool) {
    Task {
      guard let feed = await self.drafts.add(id, to: self.topic, host: self.host, again: again) else {
        return
      }
      await self.reload()
      if self.selection == .draft(id) || self.selection == nil {
        self.selection = .feed(feed.id)
      }
    }
  }

  /// Checks one feed now, from its menu.
  private func check(_ feed: HotlineServerNewsFeed) {
    self.checking {
      try await self.host.checkNewsFeed(feed)
    }
  }

  /// Checks every feed now.
  private func checkNow() {
    self.checking {
      try await self.host.checkNewsFeeds(in: self.topic.id)
    }
  }

  /// Checks feeds, saying how many articles came in, or why one couldn't be checked.
  private func checking(_ check: @escaping () async throws -> Int) {
    Task {
      self.isChecking = true
      self.outcome = nil
      defer {
        self.isChecking = false
      }
      do {
        let added = try await check()
        self.outcome = (added == 0 ? "Nothing new" : added == 1 ? "1 new article" : "\(added.formatted()) new articles", false)
      } catch {
        self.outcome = (error.localizedDescription, true)
      }
      await self.reload()
    }
  }

  private func remove(_ feed: HotlineServerNewsFeed) {
    Task {
      do {
        try await self.host.removeNewsFeed(feed)
      } catch {
        self.problem = ("The feed couldn't be removed", error.localizedDescription)
      }
      await self.reload()
    }
  }
}

/// A feed a topic has, as its row in the topic's settings says it: what it calls itself, where it
/// is, and how checking it last went.
private struct HostNewsFeedRow: View {
  let feed: HotlineServerNewsFeed

  var body: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(self.feed.title ?? self.feed.url.host() ?? self.feed.url.absoluteString)
        .lineLimit(1)
      Text(self.feed.url.absoluteString)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
      HostNewsFeedStatus(feed: self.feed)
    }
    .font(.callout)
    .padding(.vertical, 2)
  }
}

/// A feed being added, as its row in a topic's settings has it: a field for a website's address,
/// or a feed's, and under it, that it's being found, or why it couldn't be. Escape takes it away.
private struct HostNewsFeedDraftRow: View {
  let draft: HostNewsFeedDrafts.Draft
  @Binding var address: String
  var typingIn: FocusState<UUID?>.Binding
  let submit: () -> Void
  let cancel: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      TextField("Feed", text: self.$address, prompt: Text("Website or RSS feed address"))
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .focused(self.typingIn, equals: self.draft.id)
        .disabled(self.draft.isFinding)
        .onSubmit(self.submit)
        .onExitCommand(perform: self.cancel)
      if self.draft.isFinding {
        HStack(spacing: 5) {
          ProgressView()
            .controlSize(.mini)
          Text("Finding feed…")
        }
        .foregroundStyle(.secondary)
      } else if let problem = self.draft.problem {
        Text(problem)
          .foregroundStyle(.orange)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .font(.callout)
    .padding(.vertical, 2)
  }
}

/// The feeds being added in a topic's settings, as rows, before each is found and read: what's
/// typed in each, whether it's being found, and why it couldn't be. They're only kept while the
/// settings are open, as a feed's only kept once it works.
@MainActor @Observable
final class HostNewsFeedDrafts {
  struct Draft: Identifiable, Equatable {
    let id = UUID()
    var address = ""
    var isFinding = false
    var problem: String?
    /// What was tried last, which isn't tried again as the row's left, until it's changed.
    var tried: String?
  }

  private(set) var drafts: [Draft] = []

  /// A new row to type in, or the empty one there is.
  func start() -> UUID {
    if let empty = self.drafts.first(where: { $0.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.isFinding }) {
      return empty.id
    }
    let draft = Draft()
    self.drafts.append(draft)
    return draft.id
  }

  func remove(_ id: UUID) {
    self.drafts.removeAll { $0.id == id }
  }

  func removeAll() {
    self.drafts.removeAll()
  }

  /// What's typed in a row, for its field.
  func binding(for id: UUID) -> Binding<String> {
    Binding {
      self.drafts.first { $0.id == id }?.address ?? ""
    } set: { typed in
      self.type(typed, in: id)
    }
  }

  /// Types in a row, which clears why it couldn't be found, as that was of what was there.
  func type(_ typed: String, in id: UUID) {
    guard let index = self.drafts.firstIndex(where: { $0.id == id }), self.drafts[index].address != typed else {
      return
    }
    self.drafts[index].address = typed
    self.drafts[index].problem = nil
    self.drafts[index].tried = nil
  }

  /// Finds the feed typed in a row and adds it to `topic`, taking the row away, and gives it back,
  /// or keeps why it couldn't be, for the row to say. A row with nothing typed is taken away. One
  /// being found is left to it, as is what was tried last, unless it's tried `again`.
  func add(_ id: UUID, to topic: HotlineServerNewsItem, host: ServerHost, again: Bool = true) async -> HotlineServerNewsFeed? {
    guard let index = self.drafts.firstIndex(where: { $0.id == id }), !self.drafts[index].isFinding else {
      return nil
    }
    let typed = self.drafts[index].address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !typed.isEmpty else {
      self.remove(id)
      return nil
    }
    guard again || typed != self.drafts[index].tried else {
      return nil
    }
    self.drafts[index].isFinding = true
    self.drafts[index].problem = nil
    self.drafts[index].tried = typed
    do {
      let feed = try await host.addNewsFeed(typed, to: topic)
      self.remove(id)
      return feed
    } catch {
      if let index = self.drafts.firstIndex(where: { $0.id == id }) {
        self.drafts[index].isFinding = false
        self.drafts[index].problem = error.localizedDescription
      }
      return nil
    }
  }
}

/// How checking a feed last went, as its row in a topic's settings says it: waiting for you, as
/// it came from a backup, what went wrong, or when it was last checked.
struct HostNewsFeedStatus: View {
  let feed: HotlineServerNewsFeed

  var body: some View {
    if self.feed.isPaused {
      Text("Paused until you check it, since it came from a backup")
        .foregroundStyle(.orange)
    } else if let problem = self.feed.problem {
      Text(problem)
        .foregroundStyle(.orange)
        .lineLimit(2)
    } else if let checked = self.feed.checked {
      Text("Checked \(checked, format: .relative(presentation: .named))")
        .foregroundStyle(.secondary)
    } else {
      Text("Not checked yet")
        .foregroundStyle(.secondary)
    }
  }
}

/// A category's settings: its name, and what's in it, with the way to delete it, with all of that.
/// The name's saved with Return, or Done.
struct HostNewsCategorySheet: View {
  let host: ServerHost
  let category: HotlineServerNewsItem
  let delete: () -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  /// What's in it, all the way down, once it's been counted.
  @State private var contents: (categories: Int, topics: Int, articles: Int)?
  @State private var confirmingDelete = false
  @State private var problem: (title: String, reason: String)?

  init(host: ServerHost, category: HotlineServerNewsItem, delete: @escaping () -> Void) {
    self.host = host
    self.category = category
    self.delete = delete
    self._name = State(initialValue: category.name)
  }

  var body: some View {
    Form {
      TextField("Name", text: self.$name)
        .onSubmit {
          Task {
            await self.rename()
          }
        }
      LabeledContent("Contains") {
        Text(self.contentsSummary)
      }
    }
    .formStyle(.grouped)
    .frame(width: 420)
    .task {
      self.contents = await self.count(in: self.category.id)
    }
    .toolbar {
      ToolbarItem(placement: .destructiveAction) {
        Button("Delete Category…", role: .destructive) {
          self.confirmingDelete = true
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          Task {
            if await self.rename() {
              self.dismiss()
            }
          }
        }
      }
    }
    .alert("Delete the category “\(self.category.name)”?", isPresented: self.$confirmingDelete) {
      Button("Delete", role: .destructive) {
        self.delete()
        self.dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Everything in it is deleted too. This can't be undone.")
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
  }

  /// What's in it, as "2 categories, 4 topics and 120 articles", leaving out what there's none of.
  private var contentsSummary: String {
    guard let contents = self.contents else {
      return "…"
    }
    func counted(_ count: Int, _ one: String, _ many: String) -> String? {
      count == 0 ? nil : count == 1 ? "1 \(one)" : "\(count.formatted()) \(many)"
    }
    let parts = [
      counted(contents.categories, "category", "categories"),
      counted(contents.topics, "topic", "topics"),
      counted(contents.articles, "article", "articles"),
    ].compactMap { $0 }
    guard let last = parts.last else {
      return "Nothing yet"
    }
    return parts.count == 1 ? last : parts.dropLast().joined(separator: ", ") + " and " + last
  }

  /// How many categories, topics and articles are in a category, all the way down.
  private func count(in parent: Int64) async -> (categories: Int, topics: Int, articles: Int) {
    var total = (categories: 0, topics: 0, articles: 0)
    for item in await self.host.newsItems(in: parent) {
      if item.kind == .bundle {
        let inside = await self.count(in: item.id)
        total = (total.categories + 1 + inside.categories, total.topics + inside.topics, total.articles + inside.articles)
      } else {
        total = (total.categories, total.topics + 1, total.articles + item.count)
      }
    }
    return total
  }

  /// The name typed, given to the category if it's changed, saying why it couldn't be, if it
  /// couldn't, and whether it was.
  @discardableResult
  private func rename() async -> Bool {
    guard self.name.trimmingCharacters(in: .whitespaces) != self.category.name else {
      return true
    }
    do {
      self.name = try await self.host.renameNewsItem(self.category, to: self.name).name
      return true
    } catch {
      self.problem = ("The category couldn't be renamed", error.localizedDescription)
      return false
    }
  }
}
#endif
