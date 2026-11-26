import SwiftUI

/// Writing a post for the board of the server you're on, as yourself, with your name and icon at
/// the top as everyone's are. Once it's posted, the board goes to it. See `BoardPostSheet`.
struct MessageBoardEditorView: View {
  @Environment(HotlineState.self) private var model: HotlineState

  var body: some View {
    @Bindable var model = self.model
    BoardPostSheet(text: $model.boardDraft, placeholder: self.placeholder) {
      UserIconView(iconID: self.model.ownIconID)
      Text(self.model.ownUser?.name ?? Prefs.shared.username)
        .fontWeight(.semibold)
        .lineLimit(1)
    } post: { text in
      do {
        try await self.model.postToMessageBoard(text: text)
      } catch HotlineClientError.timeout {
        // A server that never said may have posted it anyway, and then it went.
        guard await self.isOnBoard(text) else {
          throw HotlineClientError.timeout
        }
      }
    } posted: { text in
      // Yours, at the top, as the board shows it, or what's at the top if it's gone by another name.
      Task {
        let _ = try? await self.model.getMessageBoard()
        let posted = self.model.messageBoard.first(where: { $0.body == text }) ?? self.model.messageBoard.first
        self.model.boardPostToReveal = posted?.reference
      }
    }
  }

  /// What the post says before anything's written in it: who it's for, by the server's name, as the
  /// window has it, or else the board.
  private var placeholder: String {
    self.model.serverTitle.isBlank ? "Write a post for the board…" : "Write a post for \(self.model.serverTitle)…"
  }

  /// Whether a post that the server never answered for is on the board anyway, as some servers
  /// post without saying so, and posting it again would put it there twice.
  private func isOnBoard(_ text: String) async -> Bool {
    guard (try? await self.model.getMessageBoard()) != nil else {
      return false
    }
    return self.model.messageBoard.contains { $0.body == text }
  }
}

/// Writing a post for a board, across all of the sheet, as a post is across the board, with who
/// it's from at the top, as the board will show them, so it's the post as it'll be. The board shows
/// Markdown's bold, italic, underline, strikethrough, code, code blocks, links, headings, quotes and
/// lists, and so does what you write, as you write it, with the marks kept but faint, and code
/// blocks colored as chat colors them. The buttons at the bottom on the left, and their keys, put
/// the marks around what's selected, or take them away, as they do for a private message. A picture
/// dropped in becomes a drawing of it, in characters, as ASCII art. Cancel throws away what's
/// written, and asks first, once you've written something. A post is only as long as the board
/// takes, and near that, it says how much more there's room for, beside Cancel. If it isn't posted,
/// it says why, when the board said, and it's still here to try again.
///
/// It's yours on a server you're on, or your own server's, from Settings.
struct BoardPostSheet<Poster: View>: View {
  @Environment(\.dismiss) private var dismiss

  @Binding var text: String
  /// What it says before anything's written in it.
  let placeholder: String
  /// The most a post can be, in bytes, on the board it's for.
  var limit = Markdown.maximumLength
  /// Who it's from, as the board will show them, at the top of it.
  @ViewBuilder let poster: () -> Poster
  /// Posts what's written, or throws why it wasn't.
  let post: (String) async throws -> Void
  /// Once it's posted, with what it says.
  var posted: (String) -> Void = { _ in }

  /// How far in from the sheet's edges the post is, as far as a post on the board is in from its
  /// card's.
  private static var inset: NSSize {
    NSSize(width: 24, height: 24)
  }

  @State private var editor = MarkdownEditor()
  @State private var posting: Bool = false
  @State private var failed: Bool = false
  /// Why it wasn't posted, when the board said, to say so.
  @State private var refusal: String?
  /// What it opened with, like a quote, which isn't something you've written.
  @State private var openedWith = ""
  @State private var confirmingDiscard = false
  /// How big it opens: as big as it was last made, or else as it's meant to be.
  @State private var opening: CGSize = {
    let saved = NSSizeFromString(Prefs.shared.boardPostSize)
    return saved.width >= Self.smallest.width && saved.height >= Self.smallest.height ? saved : CGSize(width: 540, height: 480)
  }()
  /// How big it is, as it's shown, to keep once it's made bigger or smaller.
  @State private var shown = ShownSize()

  /// As small as there's room for the post in.
  private static var smallest: CGSize {
    CGSize(width: 440, height: 380)
  }

  var body: some View {
    let post = MessageBoardPost.cleaned(self.text)
    let room = self.limit - post.utf8.count

    // The post, as it'll be on the board, which is all there is to say what it's for: its header,
    // as tall as the board's, and what it says, under it, to the bottom bar, with its formatting.
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        self.poster()
        Spacer()
        // When it is, or if it didn't go through, that it didn't.
        if self.failed {
          Label("not posted", systemImage: "exclamationmark.circle.fill")
            .foregroundStyle(.red)
            .help("It didn't go through. Try posting it again.")
            .transition(.opacity)
        }
        else {
          Text("now")
            .foregroundStyle(.secondary)
        }
      }
      .padding(.vertical, 16)
      .padding(.horizontal, Self.inset.width)
      .serverBackground(.postHeader)

      PostEditor(text: self.$text, controller: self.editor, inset: Self.inset)
        .overlay(alignment: .topLeading) {
          if self.text.isEmpty {
            Text(self.placeholder)
              .foregroundStyle(.tertiary)
              .padding(.horizontal, Self.inset.width)
              .padding(.vertical, Self.inset.height)
              .allowsHitTesting(false)
          }
        }
    }
    .serverBackground(.post)
    .frame(minWidth: Self.smallest.width, idealWidth: self.opening.width, maxWidth: .infinity, minHeight: Self.smallest.height, idealHeight: self.opening.height, maxHeight: .infinity)
    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
      self.shown.size = size
    }
    .background(ResizableSheet(smallest: Self.smallest, opening: self.opening, shown: self.shown) { size in
      Prefs.shared.boardPostSize = NSStringFromSize(size)
    })
    // As big as it's meant to be, as above.
    .presentationSizing(.fitted)
    .onAppear {
      self.openedWith = self.text
    }
    .discardConfirmation("Discard this post?", isPresented: self.$confirmingDiscard, discard: self.discard)
    // Why it was turned away, as it's for you to put right: shorten it, or wait.
    .alert("Your post wasn’t posted", isPresented: Binding {
      self.refusal != nil
    } set: { shown in
      if !shown {
        self.refusal = nil
      }
    }) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(self.refusal ?? "")
    }
    .toolbar {
      if self.posting {
        ToolbarItem {
          ProgressView()
            .controlSize(.small)
        }
      }

      // The formatting, at the bottom on the left, across from Cancel and Post, as the private
      // message sheet has it. See there.
      ToolbarItem(placement: .destructiveAction) {
        PostFormattingBar(editor: self.editor)
      }

      ToolbarItem(placement: .cancellationAction) {
        PostCancelButton(room: room, what: "A post", most: self.limit) {
          if self.text.isWritten(besides: self.openedWith) {
            self.confirmingDiscard = true
          }
          else {
            self.discard()
          }
        }
      }

      ToolbarItem(placement: .confirmationAction) {
        Button("Post") {
          self.send()
        }
        .buttonStyle(.borderedProminent)
        // Return is for new lines.
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(post.isEmpty || room < 0 || self.posting)
        .help("Post to the Board (⌘↩)")
      }
    }
  }

  /// Throws away what's written, and puts the sheet away.
  private func discard() {
    self.text = ""
    self.dismiss()
  }

  /// Posts it, and once it's on the board, puts the sheet away. If it doesn't go through, it's
  /// still here to try again, saying why, when the board said.
  private func send() {
    let text = MessageBoardPost.cleaned(self.text)
    guard !text.isEmpty else {
      return
    }

    self.posting = true
    withAnimation(.easeOut(duration: 0.15)) {
      self.failed = false
    }
    Task {
      do {
        try await self.post(text)
      }
      catch {
        self.posting = false
        withAnimation(.easeOut(duration: 0.15)) {
          self.failed = true
        }
        if case HotlineClientError.serverError(_, let message?) = error, !message.isEmpty {
          self.refusal = message
        }
        else if let reason = (error as? LocalizedError)?.errorDescription, !reason.isEmpty {
          self.refusal = reason
        }
        return
      }
      self.text = ""
      self.posting = false
      self.dismiss()
      self.posted(text)
    }
  }
}
