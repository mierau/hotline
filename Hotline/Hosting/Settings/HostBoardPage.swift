#if os(macOS)
import SwiftUI

/// The message board, as one document, edited where it's shown, as 1.9's hosts edited the board's
/// file: every post as the board shows it, newest first, with who posted it and when above it,
/// which stay as they are, and what it says under that, to change, in Markdown, as a post's
/// written. A change is saved a moment after you stop typing, and as you go on to something else,
/// as Notes saves. A post's only taken off once you've said so, as that can't be undone. Posts
/// that come while it's open appear at the top, unless you're writing in one.
struct HostBoardPage: View {
  let host: ServerHost

  /// The posts, newest first, read a page at a time, as they're scrolled to.
  @State private var drafts: [HostBoardDraft] = []
  /// Whether every post's been read.
  @State private var readAll = false
  @State private var reading = false
  @Environment(\.openWindow) private var openWindow
  /// The post being asked about taking off.
  @State private var deleting: HostBoardDraft?
  /// The post whose poster's being asked about banning.
  @State private var banning: HostBoardDraft?
  /// Whether a post's being written, what it says so far, and who it's from: a name typed for it,
  /// or empty for your server's.
  @State private var composing = false
  @State private var draft = ""
  @State private var postName = ""
  @State private var confirmingClear = false
  /// What couldn't be done, and why, to say so.
  @State private var problem: (title: String, reason: String)?

  /// How many posts are read at a time, which is more than fill it.
  private static let page = 50

  var body: some View {
    ScrollView(.vertical) {
      VStack(spacing: 16) {
        // Off, its posts are still here, to tidy before it's on again.
        HostSpaceCard(
          host: self.host, title: "Message Board", line: "A space for server-wide announcements and requests.",
          isOn: self.host.binding(\.hasMessageBoard), guests: HostGuestAccess.board
        )
        // Headed as a form's section is, with how many there are, so what's under it reads as the
        // board's posts, and not as more settings, beside small capsules for the board as a whole:
        // clearing it, which asks first, and writing a new post, at the end.
        if !self.drafts.isEmpty || self.readAll {
          let count = self.host.newsCounts?.posts ?? self.drafts.count
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(count == 0 ? "Posts" : count == 1 ? "1 Post" : "\(count.formatted()) Posts")
              .font(.headline)
              .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
              if count > 0 {
                Button("Clear…") {
                  self.confirmingClear = true
                }
                .help("Clear the message board")
                .accessibilityLabel("Clear Message Board")
              }
              Button("New Post") {
                self.postName = self.host.boardPostName
                self.composing = true
              }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
          }
          .padding(.horizontal, 10)
          .padding(.top, 8)
          .padding(.bottom, -6)
          if self.drafts.isEmpty {
            Text("No posts yet")
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.leading, 10)
          }
        }
        ForEach(self.drafts) { draft in
          HostBoardPostEditor(draft: draft) {
            self.save(draft)
          } hide: {
            self.hide(draft)
          } delete: {
            self.deleting = draft
          } showActivity: {
            self.host.requestActivity(of: draft.post.visitor)
            self.openWindow(id: HostActivityWindow.id)
          } ban: {
            self.banning = draft
          }
        }
        // Where the next page is read, once it's scrolled to.
        if !self.readAll {
          ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .onScrollVisibilityChange { visible in
              guard visible else {
                return
              }
              let shown = self.drafts.count
              Task {
                await self.readMore(after: shown)
              }
            }
        }
      }
      .padding(20)
    }
    .serverBackground(.page)
    .navigationTitle("Message Board")
    // Read again every few seconds while it's open, as posts come in.
    .task(id: self.host.activityVersion) {
      await self.host.countNews()
      await self.readMore(after: 0)
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        // Not once more as it's stopped, as it is when a change starts another in its place.
        guard !Task.isCancelled else {
          return
        }
        await self.readNewer()
        await self.host.countNews()
      }
    }
    // Anything still being written, saved as it's left.
    .onDisappear {
      for draft in self.drafts {
        self.save(draft)
      }
    }
    .alert(self.deleteTitle, isPresented: Binding {
      self.deleting != nil
    } set: { shown in
      if !shown {
        self.deleting = nil
      }
    }) {
      Button("Delete", role: .destructive) {
        if let draft = self.deleting {
          self.delete(draft)
        }
      }
      Button("Cancel", role: .cancel) {
        // Emptied, and kept after all, it says what it did.
        if let draft = self.deleting, draft.isBlank {
          draft.text = draft.post.text
        }
      }
    } message: {
      Text("It will be taken off the board. This can't be undone.")
    }
    // From your server, by its name, or by whatever name you type where its name goes, which is
    // kept for your next post.
    .sheet(isPresented: self.$composing) {
      BoardPostSheet(text: self.$draft, placeholder: "Write a post for your message board…", limit: HotlineServer.boardPostLimit) {
        // As big as someone's icon is beside their name.
        Image("Server")
          .resizable()
          .scaledToFit()
          .frame(width: 16, height: 16)
          .accessibilityHidden(true)
        TextField("From", text: self.$postName, prompt: Text(self.host.configuration.name))
          .textFieldStyle(.plain)
          .fontWeight(.semibold)
          .lineLimit(1)
          .help("The name your post appears under. Leave it blank to use your server’s name.")
          .onChange(of: self.postName) { _, typed in
            let kept = AccountDetailsView.limited(typed, characters: AccountDetailsView.nameLimit.characters, bytes: AccountDetailsView.nameLimit.bytes)
            if kept != typed {
              self.postName = kept
            }
          }
      } post: { text in
        try await self.host.postToBoard(text, as: self.postName)
      } posted: { _ in
        // The heading's count is already up to date, from posting.
        Task { await self.readNewer() }
      }
    }
    // Everything they posted goes too, as cleaning up after them is why they're banned.
    .hostBanSheet(name: self.banning.flatMap { $0.post.name.isEmpty ? nil : $0.post.name }, isPresented: Binding {
      self.banning != nil
    } set: { shown in
      if !shown {
        self.banning = nil
      }
    }, offersThirtyMinutes: self.host.isRunning, explanation: "They’ll be disconnected, and no one at their address can connect until the ban ends. Everything they posted is taken off the board.") { length, reason in
      if let draft = self.banning {
        self.ban(draft, for: length, reason: reason)
      }
    }
    .alert("Clear the message board?", isPresented: self.$confirmingClear) {
      Button("Clear Board", role: .destructive) {
        self.clear()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      let count = self.host.newsCounts?.posts ?? self.drafts.count
      Text(count == 1 ? "The post will be taken off. This can't be undone." : "All \(count.formatted()) posts will be taken off. This can't be undone.")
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

  /// Whose post's being asked about, by name.
  private var deleteTitle: String {
    guard let name = self.deleting?.post.name, !name.isEmpty else {
      return "Delete this post?"
    }
    return "Delete \(name)’s post?"
  }

  /// The next page of posts, older than those read, until there are none, once the end of the
  /// `shown` posts read so far has been scrolled to, and not if more have been read since.
  private func readMore(after shown: Int) async {
    guard !self.reading, !self.readAll, shown == self.drafts.count else {
      return
    }
    self.reading = true
    let page = await self.host.boardPosts(limit: Self.page, before: self.drafts.last?.id)
    let read = Set(self.drafts.map { $0.id })
    self.drafts += page.filter { !read.contains($0.id) }.map(HostBoardDraft.init)
    if page.count < Self.page {
      self.readAll = true
    }
    self.reading = false
  }

  /// Posts newer than those shown, at the top, unless one's being written in, as everything under
  /// them would move.
  private func readNewer() async {
    guard !self.reading, !self.drafts.contains(where: { $0.isFocused }) else {
      return
    }
    let page = await self.host.boardPosts(limit: Self.page)
    // Judged by what's shown once it's read, as another read may have put some in meanwhile.
    let newer = HostBoardDraft.newer(in: page, than: self.drafts)
    guard !newer.isEmpty, !self.drafts.contains(where: { $0.isFocused }) else {
      return
    }
    self.drafts.insert(contentsOf: newer.map(HostBoardDraft.init), at: 0)
  }

  /// Saves what a post says now, if it's changed. With nothing left in it, it's asked about taking
  /// it off instead, as deleting does, and one too long to keep says so. Changed again while it's
  /// saved, it's saved again after.
  private func save(_ draft: HostBoardDraft) {
    guard draft.text != draft.post.text, !draft.isSaving else {
      return
    }
    guard !draft.isBlank else {
      if !draft.isFocused {
        self.deleting = draft
      }
      return
    }
    guard draft.room >= 0 else {
      if !draft.isFocused {
        self.problem = (self.title(saving: draft), "Posts can be up to \(HotlineServer.boardPostLimit.formatted()) bytes. Shorten it to save it.")
      }
      return
    }
    draft.isSaving = true
    let text = draft.text
    Task {
      do {
        if let saved = try await self.host.editBoardPost(draft.post, text: text) {
          draft.post = saved
          // As it was saved, if that's not quite as it was written, once it's left.
          if !draft.isFocused, draft.text == text, saved.text != text {
            draft.text = saved.text
          }
        } else {
          self.drafts.removeAll { $0.id == draft.id }
        }
      } catch {
        self.problem = (self.title(saving: draft), error.localizedDescription)
      }
      draft.isSaving = false
      if draft.text != text {
        self.save(draft)
      }
    }
  }

  /// Takes the keys from posts that are going, and forgets what could be undone in the window, as
  /// what was written in them can't be undone once they're gone.
  private func letGo(of drafts: [HostBoardDraft]) {
    for draft in drafts {
      guard let textView = draft.editor.textView else {
        continue
      }
      if textView.window?.firstResponder === textView {
        textView.window?.makeFirstResponder(nil)
      }
      textView.undoManager?.removeAllActions()
    }
  }

  private func title(saving draft: HostBoardDraft) -> String {
    draft.post.name.isEmpty ? "This post couldn't be saved" : "\(draft.post.name)’s post couldn't be saved"
  }

  private func delete(_ draft: HostBoardDraft) {
    self.letGo(of: [draft])
    Task {
      do {
        try await self.host.deleteBoardPost(draft.post)
        withAnimation(.smooth(duration: 0.25)) {
          self.drafts.removeAll { $0.id == draft.id }
        }
      } catch {
        self.problem = ("The post couldn't be deleted", error.localizedDescription)
      }
    }
  }

  /// Hides a post from everyone, or shows it again.
  private func hide(_ draft: HostBoardDraft) {
    Task {
      do {
        if let changed = try await self.host.hideBoardPost(draft.post, !draft.post.isHidden) {
          withAnimation(.smooth(duration: 0.2)) {
            draft.post = changed
          }
        } else {
          self.drafts.removeAll { $0.id == draft.id }
        }
      } catch {
        self.problem = ("The post couldn't be hidden", error.localizedDescription)
      }
    }
  }

  /// Bans whoever made a post, for `length`, or forever without one, for `reason`, and takes
  /// everything they posted off the board.
  private func ban(_ draft: HostBoardDraft, for length: Duration?, reason: String) {
    guard let visitor = draft.post.visitor else {
      return
    }
    let theirs = self.drafts.filter { $0.post.visitor == visitor }
    self.letGo(of: theirs)
    Task {
      do {
        try await self.host.banPoster(of: draft.post, for: length, reason: reason)
        withAnimation(.smooth(duration: 0.25)) {
          self.drafts.removeAll { $0.post.visitor == visitor }
        }
      } catch {
        self.problem = ("Their posts couldn't all be taken off", error.localizedDescription)
      }
    }
  }

  private func clear() {
    self.letGo(of: self.drafts)
    Task {
      do {
        try await self.host.clearBoard()
        self.drafts = []
        self.readAll = true
      } catch {
        self.problem = ("The board couldn't be cleared", error.localizedDescription)
      }
    }
  }
}

/// A post on the board, as it's being changed: the post as it is on the board, what it says now,
/// whether it's being saved, or written in, its editor, for the formatting, and how tall its words
/// are, once they're laid out.
@MainActor @Observable
final class HostBoardDraft: Identifiable {
  var post: HotlineServerBoardPost
  var text: String
  var isSaving = false
  /// Whether it's being written in, which its words having the keys says.
  var isFocused = false
  var height: CGFloat?
  let editor = MarkdownEditor()

  /// The post's, which stays the same as it's saved.
  let id: Int64

  init(_ post: HotlineServerBoardPost) {
    self.id = post.id
    self.post = post
    self.text = post.text
  }

  /// The posts of `page`, the newest first, that are newer than any `shown`, and not among them,
  /// to put at the top.
  static func newer(in page: [HotlineServerBoardPost], than shown: [HostBoardDraft]) -> [HotlineServerBoardPost] {
    let newest = shown.first?.id ?? 0
    let ids = Set(shown.map(\.id))
    return page.filter { $0.id > newest && !ids.contains($0.id) }
  }

  /// Whether nothing's left in it, which takes it off, once that's said, as deleting it does.
  var isBlank: Bool {
    self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// How much more there's room for, on this server's board.
  var room: Int {
    HotlineServer.boardPostLimit - self.text.utf8.count
  }

  /// About how tall its words are, by its lines, with `inset` above and below them, until they're
  /// laid out.
  func estimatedHeight(inset: NSSize) -> CGFloat {
    let lines = self.text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
    return CGFloat(lines) * 17 + inset.height * 2
  }
}

/// A post on the board, as the board shows it: who posted it and when, which stay as they are,
/// over what it says, to change, with a menu of what can be done about it, and who posted it:
/// hiding it, deleting it, seeing what they've done on the server, and banning them. Hidden, it
/// says so, and is dimmed. It's saved a moment after typing stops, and as its words give up the
/// keys.
private struct HostBoardPostEditor: View {
  @Bindable var draft: HostBoardDraft
  let save: () -> Void
  let hide: () -> Void
  let delete: () -> Void
  let showActivity: () -> Void
  let ban: () -> Void

  /// How far in its words are from its edges, and its header's.
  private static let inset = NSSize(width: 20, height: 16)
  /// How much of a hidden post shows.
  private static let hiddenOpacity = 0.45

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        // Dimmed, all but its menu, while it's hidden, as what's hidden in the Finder is.
        HStack(spacing: 8) {
          Text(self.draft.post.name.isEmpty ? "Unknown" : self.draft.post.name)
            .fontWeight(.semibold)
            .lineLimit(1)
            .truncationMode(.tail)
          Spacer(minLength: 8)
          if self.draft.isSaving {
            HostDelayedSpinner(label: "Saving")
          }
          PostRoomLeft(room: self.draft.room, what: "A post", most: HotlineServer.boardPostLimit)
          // Hidden, that's what it says where its time is, which is in its help.
          if self.draft.post.isHidden {
            Label("Hidden", systemImage: "eye.slash")
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .help("Only you can see this post. It's kept, but sent to no one. Posted \(self.draft.post.posted.formatted(date: .long, time: .shortened)).")
          } else {
            Text(self.draft.post.posted, format: .relative(presentation: .named))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .help(self.draft.post.posted.formatted(date: .long, time: .shortened))
          }
        }
        .opacity(self.draft.post.isHidden ? Self.hiddenOpacity : 1)
        Menu {
          self.actions
        } label: {
          // At the end of what it's in, as far in as the name's at the start, with room beside it to
          // click.
          Image(systemName: "ellipsis")
            .frame(width: 18, height: 18, alignment: .trailing)
            .contentShape(.rect)
        }
        // Plain, as a borderless one keeps room around it, which puts it further in from the end
        // than the name is from the start.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Hide, Delete or Ban")
        .accessibilityLabel(self.draft.post.name.isEmpty ? "Actions for This Post" : "Actions for \(self.draft.post.name)’s Post")
      }
      .padding(.vertical, 12)
      .padding(.horizontal, Self.inset.width)
      .serverBackground(.postHeader)
      // The same, a right-click away, on its header, as its words have their own menu.
      .contextMenu {
        self.actions
      }

      PostEditor(text: self.$draft.text, controller: self.draft.editor, startsHere: false, inset: Self.inset, onEndEditing: {
        self.draft.isFocused = false
        self.save()
      }, onFit: { height in
        if self.draft.height != height {
          self.draft.height = height
        }
      })
      .frame(height: self.draft.height ?? self.draft.estimatedHeight(inset: Self.inset))
      .opacity(self.draft.post.isHidden ? Self.hiddenOpacity : 1)
    }
    .serverBackground(.post)
    .clipShape(.rect(cornerRadius: 12))
    .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)
    // Whether its words have the keys, as the formatting menu's told.
    .onChange(of: MarkdownEditorFocus.shared.editor === self.draft.editor, initial: true) { _, focused in
      if focused {
        self.draft.isFocused = true
      }
    }
    // A moment after typing stops.
    .task(id: self.draft.text) {
      try? await Task.sleep(for: .seconds(1))
      guard !Task.isCancelled else {
        return
      }
      self.save()
    }
  }

  /// What can be done about it, and whoever posted it.
  @ViewBuilder
  private var actions: some View {
    let name = self.draft.post.name.isEmpty ? nil : self.draft.post.name
    if self.draft.post.isHidden {
      Button("Show Post", systemImage: "eye", action: self.hide)
    } else {
      Button("Hide Post", systemImage: "eye.slash", action: self.hide)
    }
    Button("Delete Post…", systemImage: "trash", role: .destructive, action: self.delete)
    Divider()
    Button(name.map { "Show \($0)’s Activity" } ?? "Show Their Activity", systemImage: "clock", action: self.showActivity)
      .disabled(self.draft.post.visitor == nil)
    Button(name.map { "Ban \($0)…" } ?? "Ban Them…", systemImage: "nosign", role: .destructive, action: self.ban)
      .disabled(!self.draft.post.canBeBanned)
  }
}
#endif
