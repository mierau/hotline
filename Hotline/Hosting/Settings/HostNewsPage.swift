#if os(macOS)
import SwiftUI

/// The message board and news: the board's latest posts, to take off any that shouldn't be there,
/// as nothing else can, and how much news there is, with the way into it, as your server's admin.
struct HostNewsPage: View {
  let host: ServerHost

  @Environment(\.openWindow) private var openWindow
  @State private var posts: [HotlineServerBoardPost] = []
  @State private var confirmingClear = false
  /// Why posts couldn't be taken off, to say so.
  @State private var problem: String?

  /// The most posts listed, newest first.
  static let shown = 50

  var body: some View {
    Form {
      Section {
        if self.posts.isEmpty {
          Text("No posts yet")
            .foregroundStyle(.secondary)
        }
        ForEach(self.posts) { post in
          HostBoardPostRow(post: post) {
            Task {
              await self.delete(post)
            }
          }
        }
        let older = (self.host.newsCounts?.posts ?? 0) - self.posts.count
        if !self.posts.isEmpty, older > 0 {
          Text(older == 1 ? "And 1 older post" : "And \(older.formatted()) older posts")
            .foregroundStyle(.secondary)
        }
      } header: {
        Text("Message Board")
      } footer: {
        HStack {
          Spacer()
          Button("Clear Board…", role: .destructive) {
            self.confirmingClear = true
          }
          .disabled(self.posts.isEmpty)
        }
      }

      Section {
        LabeledContent("Topics", value: (self.host.newsCounts?.topics ?? 0).formatted())
        LabeledContent("Articles", value: (self.host.newsCounts?.articles ?? 0).formatted())
        HostControlRow {
          Text("Topics and articles")
          Text(self.host.state == .running ? "Make, delete and moderate them in your server's window, as its admin." : "Start your server to open its news.")
        } controls: {
          Button("Open News…") {
            self.host.openNews(with: self.openWindow)
          }
          .disabled(self.host.state != .running)
        }
      } header: {
        Text("News")
      } footer: {
        HostFootnote("Who can read, post and delete is set for each account, and for guests with Allow guests ▸ Edit… in Accounts.")
      }
    }
    .formStyle(.grouped)
    .navigationTitle("News")
    // Read again every few seconds while it's open, as posts come in.
    .task(id: self.host.activityVersion) {
      while !Task.isCancelled {
        await self.refresh()
        try? await Task.sleep(for: .seconds(5))
      }
    }
    .alert("Clear the message board?", isPresented: self.$confirmingClear) {
      Button("Clear Board", role: .destructive) {
        Task {
          await self.clear()
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      let count = self.host.newsCounts?.posts ?? self.posts.count
      Text(count == 1 ? "The post will be taken off. This can't be undone." : "All \(count.formatted()) posts will be taken off. This can't be undone.")
    }
    .alert("Posts couldn't be taken off", isPresented: Binding {
      self.problem != nil
    } set: { shown in
      if !shown {
        self.problem = nil
      }
    }) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(self.problem ?? "")
    }
  }

  private func refresh() async {
    let posts = await self.host.boardPosts(limit: Self.shown)
    if posts != self.posts {
      self.posts = posts
    }
    await self.host.countNews()
  }

  private func delete(_ post: HotlineServerBoardPost) async {
    do {
      try await self.host.deleteBoardPost(post)
      self.posts.removeAll { $0.id == post.id }
    } catch {
      self.problem = error.localizedDescription
    }
  }

  private func clear() async {
    do {
      try await self.host.clearBoard()
      self.posts = []
    } catch {
      self.problem = error.localizedDescription
    }
  }
}

/// A post on the board: who posted it and when, the start of what it says, and a button to take
/// it off.
private struct HostBoardPostRow: View {
  let post: HotlineServerBoardPost
  let delete: () -> Void

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Text(self.post.name)
            .fontWeight(.medium)
          Text(self.post.posted, format: .relative(presentation: .named))
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        Text(self.post.text.trimmingCharacters(in: .whitespacesAndNewlines))
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .truncationMode(.tail)
      }
      Spacer(minLength: 0)
      Button(role: .destructive, action: self.delete) {
        Image(systemName: "trash")
      }
      .buttonStyle(.borderless)
      .help("Take This Post Off the Board")
      .accessibilityLabel("Delete Post by \(self.post.name)")
    }
    .padding(.vertical, 2)
  }
}
#endif
