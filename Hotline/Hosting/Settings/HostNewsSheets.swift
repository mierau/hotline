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

/// A topic's settings: its name, whether only admins start threads, and the feeds its articles
/// come from, each with how checking it last went, to add to, check, and take away, which keeps
/// what came from them. Feeds change as they're added and taken away, as trackers do, and the
/// switch as it's switched. The name's saved with Return, or Done.
struct HostNewsTopicSheet: View {
  let host: ServerHost
  let topic: HotlineServerNewsItem
  let delete: () -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var onlyAdmins: Bool
  @State private var feeds: [HotlineServerNewsFeed] = []
  @State private var selection: HotlineServerNewsFeed.ID?
  @State private var address = ""
  /// Whether a feed's being found and added, or every feed checked, now.
  @State private var isAdding = false
  @State private var isChecking = false
  /// What adding or checking said: what went wrong, or how many came in.
  @State private var outcome: (text: String, isProblem: Bool)?
  @State private var removing: HotlineServerNewsFeed?
  @State private var confirmingDelete = false
  @State private var problem: (title: String, reason: String)?
  @FocusState private var addingFocused: Bool

  init(host: ServerHost, topic: HotlineServerNewsItem, delete: @escaping () -> Void) {
    self.host = host
    self.topic = topic
    self.delete = delete
    self._name = State(initialValue: topic.name)
    self._onlyAdmins = State(initialValue: topic.onlyAdminsStartThreads)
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
        HostSheetHeader(title: "Feeds", explanation: "Articles from a website’s feed come in here as it posts them. While it has feeds, only admins start threads in this topic.")
        List(selection: self.$selection) {
          ForEach(self.feeds) { feed in
            VStack(alignment: .leading, spacing: 1) {
              Text(feed.title ?? feed.url.host() ?? feed.url.absoluteString)
                .lineLimit(1)
              Text(feed.url.absoluteString)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
              HostNewsFeedStatus(feed: feed)
            }
            .font(.callout)
            .padding(.vertical, 2)
            .tag(feed.id)
          }
        }
        .listStyle(.bordered)
        .alternatingRowBackgrounds()
        .overlay {
          if self.feeds.isEmpty {
            Text("No feeds yet")
              .foregroundStyle(.secondary)
          }
        }
        .frame(height: 170)
        .onDeleteCommand {
          self.removing = self.feeds.first { $0.id == self.selection }
        }

        HStack {
          HostListButtons(canRemove: self.selection != nil) {
            self.addingFocused = true
          } remove: {
            self.removing = self.feeds.first { $0.id == self.selection }
          }
          TextField("Feed", text: self.$address, prompt: Text("Add a website or feed by its address"))
            .labelsHidden()
            .focused(self.$addingFocused)
            .onSubmit(self.add)
            .disabled(self.isAdding)
          Button("Add", action: self.add)
            .disabled(self.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || self.isAdding)
        }

        // What finding, adding or checking said, and the way to check them all now.
        HStack(alignment: .firstTextBaseline) {
          if self.isAdding {
            Text("Finding feed…")
              .foregroundStyle(.secondary)
          } else if self.isChecking {
            Text("Checking…")
              .foregroundStyle(.secondary)
          } else if let outcome = self.outcome {
            Text(outcome.text)
              .foregroundStyle(outcome.isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
              .fixedSize(horizontal: false, vertical: true)
          }
          Spacer(minLength: 8)
          Button("Check Now", action: self.checkNow)
            .disabled(self.feeds.isEmpty || self.isChecking || self.isAdding)
        }
        .font(.callout)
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

  private func reload() async {
    self.feeds = await self.host.newsFeeds(for: self.topic.id)
    if let selection = self.selection, !self.feeds.contains(where: { $0.id == selection }) {
      self.selection = nil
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

  /// Finds the feed at what's typed, a feed's address or a website's, adds it, and puts in what's
  /// there, or says why it couldn't.
  private func add() {
    let typed = self.address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !typed.isEmpty, !self.isAdding else {
      return
    }
    Task {
      self.isAdding = true
      self.outcome = nil
      defer {
        self.isAdding = false
      }
      do {
        let feed = try await self.host.addNewsFeed(typed, to: self.topic)
        self.address = ""
        await self.reload()
        self.selection = feed.id
        self.outcome = ("Added “\(feed.title ?? feed.url.host() ?? feed.url.absoluteString)”", false)
      } catch {
        self.outcome = (error.localizedDescription, true)
      }
    }
  }

  /// Checks every feed now, saying how many articles came in, or why one couldn't be checked.
  private func checkNow() {
    Task {
      self.isChecking = true
      self.outcome = nil
      defer {
        self.isChecking = false
      }
      do {
        let added = try await self.host.checkNewsFeeds(in: self.topic.id)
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
