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

// MARK: - Feeds

/// A topic's feed: where its articles come from, as RSS or Atom, how checking it last went, and
/// the ways to check it now, and to stop using it, which keeps what came from it. Saving checks the
/// feed at once, and closes once it's read, or says why it couldn't be, as it's tried again later.
struct HostNewsFeedSheet: View {
  let host: ServerHost
  let topic: HotlineServerNewsItem

  @Environment(\.dismiss) private var dismiss
  @State private var address = ""
  @State private var feed: HotlineServerNewsFeed?
  @State private var isChecking = false
  /// What checking it here said: how many came in, or what went wrong.
  @State private var outcome: (text: String, isProblem: Bool)?
  @State private var confirmingStop = false

  var body: some View {
    Form {
      Section {
        TextField("Address", text: self.$address, prompt: Text("https://example.com/feed.xml"))
          .onSubmit(self.save)
        if self.feed != nil || self.outcome != nil {
          HostControlRow {
            Text("Last checked")
            self.status
          } controls: {
            if self.feed != nil {
              Button("Check Now", action: self.checkNow)
                .disabled(self.isChecking)
            }
          }
        }
      } header: {
        Text("Feed for “\(self.topic.name)”")
      } footer: {
        // As it will be, until it's set up.
        HostFootnote(self.feed == nil
          ? "Articles in “\(self.topic.name)” will come from this feed. People will be able to reply to them, but not start threads here."
          : "Articles in “\(self.topic.name)” come from this feed. People can reply to them, but can't start threads here.")
      }
    }
    .formStyle(.grouped)
    .frame(width: 480)
    .task {
      self.feed = await self.host.newsFeed(for: self.topic.id)
      self.address = self.feed?.url.absoluteString ?? ""
    }
    .toolbar {
      if self.feed != nil {
        ToolbarItem(placement: .destructiveAction) {
          Button("Stop Using Feed", role: .destructive) {
            self.confirmingStop = true
          }
        }
      }
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          self.dismiss()
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Save", action: self.save)
          .disabled(self.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || self.isChecking)
      }
    }
    .alert("Stop using this feed?", isPresented: self.$confirmingStop) {
      Button("Stop Using Feed", role: .destructive) {
        self.stop()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("What came from it stays in “\(self.topic.name)”, and people can start threads there again.")
    }
  }

  /// How checking it went: as it's checked, what came of checking it here, and otherwise what
  /// went wrong last time, or when that was.
  @ViewBuilder
  private var status: some View {
    if self.isChecking {
      Text("Checking…")
    } else if let outcome = self.outcome {
      Text(outcome.text)
        .foregroundStyle(outcome.isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
    } else if self.feed?.isPaused == true {
      // From a backup, it waits for you to see where it's from.
      Text("Paused until you check it, since it came from a backup")
    } else if let problem = self.feed?.problem {
      Text(problem)
        .foregroundStyle(.orange)
    } else if let checked = self.feed?.checked {
      Text(checked, format: .relative(presentation: .named))
    } else {
      Text("Not yet")
    }
  }

  private func save() {
    guard !self.isChecking else {
      return
    }
    Task {
      self.isChecking = true
      defer {
        self.isChecking = false
      }
      do {
        try await self.host.setNewsFeed(self.address, for: self.topic)
        self.feed = await self.host.newsFeed(for: self.topic.id)
        try await self.host.checkNewsFeed(self.topic.id)
        self.dismiss()
      } catch {
        self.outcome = (error.localizedDescription, true)
        self.feed = await self.host.newsFeed(for: self.topic.id)
      }
    }
  }

  private func checkNow() {
    Task {
      self.isChecking = true
      defer {
        self.isChecking = false
      }
      do {
        let added = try await self.host.checkNewsFeed(self.topic.id)
        self.outcome = (added == 0 ? "Just now, with nothing new" : added == 1 ? "Just now, with 1 new article" : "Just now, with \(added.formatted()) new articles", false)
      } catch {
        self.outcome = (error.localizedDescription, true)
      }
      self.feed = await self.host.newsFeed(for: self.topic.id)
    }
  }

  private func stop() {
    Task {
      do {
        try await self.host.setNewsFeed(nil, for: self.topic)
        self.dismiss()
      } catch {
        self.outcome = (error.localizedDescription, true)
      }
    }
  }
}
#endif
