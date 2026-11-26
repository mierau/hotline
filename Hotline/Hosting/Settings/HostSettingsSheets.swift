#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Agreement

/// The agreement, written in Markdown, and as people will see it.
struct HostAgreementSheet: View {
  let agreement: String
  let save: (String) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  @State private var editor = MarkdownEditor()
  @State private var previewing = false

  /// How far in the words are, the same writing and previewing, so they stay put between the two.
  private static let inset = NSSize(width: 14, height: 12)
  private static let previewInset = Self.inset
  private static let cornerRadius: CGFloat = 10
  /// The preview button's size, and how far in it is from the editor's corner.
  private static let buttonSize: CGFloat = 32
  private static let buttonMargin: CGFloat = 8

  /// The room the preview button takes from words `inset` in from the editor's edges, with a little
  /// more beside it.
  private static func cornerClearance(inset: NSSize) -> CGSize {
    let reach = Self.buttonMargin + Self.buttonSize + 4
    return CGSize(width: reach - inset.width, height: reach - inset.height)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HostSheetHeader(title: "Server Agreement", explanation: "All users must agree to this before connecting, though it can be hidden for specific accounts.")

      // Both stay, so what's being written keeps its place, and its undo.
      ZStack {
        PostEditor(text: self.$text, controller: self.editor, inset: Self.inset, clearedCorner: Self.cornerClearance(inset: Self.inset))
          .overlay(alignment: .topLeading) {
            if self.text.isEmpty {
              Text("Write your server's agreement…")
                .foregroundStyle(.tertiary)
                .padding(.horizontal, Self.inset.width)
                .padding(.vertical, Self.inset.height)
                .allowsHitTesting(false)
            }
          }
          .opacity(self.previewing ? 0 : 1)
          .allowsHitTesting(!self.previewing)
        if self.previewing {
          ScrollView(.vertical) {
            MarkdownText(text: self.text, inset: Self.previewInset, clearedCorner: Self.cornerClearance(inset: Self.previewInset))
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .background(.background)
        }
      }
      .clipShape(.rect(cornerRadius: Self.cornerRadius))
      .overlay {
        RoundedRectangle(cornerRadius: Self.cornerRadius)
          .strokeBorder(.separator)
      }
      // Over the corner the words keep clear of, so it takes no room of its own.
      .overlay(alignment: .topTrailing) {
        HostPreviewButton(previewing: self.$previewing)
          .frame(width: Self.buttonSize, height: Self.buttonSize)
          .padding(Self.buttonMargin)
      }
      .frame(height: 260)
    }
    .padding(20)
    .frame(width: 500)
    .onAppear {
      self.text = self.agreement
    }
    .toolbar {
      if !self.previewing {
        ToolbarItem(placement: .destructiveAction) {
          PostFormattingBar(editor: self.editor)
        }
      }
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          self.dismiss()
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Save") {
          self.save(self.text.trimmingCharacters(in: .whitespacesAndNewlines))
          self.dismiss()
        }
      }
    }
  }
}

/// Previewing the agreement as people will see it, or writing it: a round glass button with an
/// eye, in the accent while it's previewing.
private struct HostPreviewButton: View {
  @Binding var previewing: Bool

  @Environment(\.hostDrawsGlass) private var drawsGlass

  var body: some View {
    let button = Button {
      self.previewing.toggle()
    } label: {
      Image(systemName: "eye")
        .font(.system(size: 14, weight: .semibold))
        .frame(width: 22, height: 22)
    }
    .buttonBorderShape(.circle)
    .help(self.previewing ? "Hide Preview" : "Show Preview")
    .accessibilityLabel("Preview")
    .accessibilityAddTraits(self.previewing ? [.isToggle, .isSelected] : .isToggle)
    switch (self.drawsGlass, self.previewing) {
    case (true, true):
      button.buttonStyle(.glassProminent)
    case (true, false):
      button.buttonStyle(.glass)
    case (false, true):
      button.buttonStyle(.borderedProminent)
    case (false, false):
      button.buttonStyle(.bordered)
    }
  }
}

// MARK: - Banners

/// A banner as it's sent, read from where it's kept, and played, when it's an animated GIF, as
/// the client plays banners.
struct HostBannerPreview: View {
  let url: URL

  @State private var image: NSImage?

  var body: some View {
    ZStack {
      Rectangle()
        .fill(.quaternary)
      if self.url.pathExtension.lowercased() == "gif" {
        AnimatedBanner(fileURL: self.url)
      } else if let image = self.image {
        Image(nsImage: image)
          .resizable()
          .aspectRatio(contentMode: .fill)
      }
    }
    .task(id: self.url) {
      // Read on the server's threads, not the main one.
      let url = self.url
      let data = try? await HotlineServerWork.run { try Data(contentsOf: url) }
      self.image = data.flatMap(NSImage.init(data:))
    }
  }
}

// MARK: - Trackers

/// The trackers the server's listed on, and how listing it on each last went.
struct HostTrackersSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss
  @State private var selection: UUID?
  @State private var newTracker = ""
  @FocusState private var addingFocused: Bool

  var body: some View {
    let trackers = self.host.configuration.trackers
    VStack(alignment: .leading, spacing: 12) {
      HostSheetHeader(title: "Trackers", explanation: "Trackers list servers for anyone to find, so yours has to be reachable from the internet. They hear from it every five minutes, and soon after anyone comes or goes.")

      List(selection: self.$selection) {
        ForEach(trackers) { tracker in
          VStack(alignment: .leading, spacing: 1) {
            Text(tracker.port == HotlineServerConfiguration.Tracker.defaultPort ? tracker.host : "\(tracker.host):\(tracker.port)")
            self.status(of: tracker)
              .font(.caption)
          }
          .padding(.vertical, 2)
          .tag(tracker.id)
        }
      }
      .listStyle(.bordered)
      .alternatingRowBackgrounds()
      .overlay {
        if trackers.isEmpty {
          Text("No trackers yet.")
            .foregroundStyle(.secondary)
        }
      }
      .frame(height: 160)

      HStack {
        HostListButtons(canRemove: self.selection != nil) {
          self.addingFocused = true
        } remove: {
          self.host.update { $0.trackers.removeAll { $0.id == self.selection } }
          self.selection = nil
        }
        TextField("Tracker", text: self.$newTracker, prompt: Text("Add a tracker, like hltracker.com"))
          .labelsHidden()
          .focused(self.$addingFocused)
          .onSubmit(self.addTracker)
        Button("Add", action: self.addTracker)
          .disabled(self.newTracker.trimmingCharacters(in: .whitespaces).isEmpty)
      }
    }
    .padding(20)
    .frame(width: 460)
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.dismiss()
        }
      }
    }
  }

  @ViewBuilder
  private func status(of tracker: HotlineServerConfiguration.Tracker) -> some View {
    switch self.host.trackerResults[tracker.id] {
    case .sent(let date)?:
      Text("Listed \(date, format: .relative(presentation: .named))")
        .foregroundStyle(.secondary)
    case .failed(let reason)?:
      Text(reason)
        .foregroundStyle(.red)
    case nil:
      Text(self.host.isRunning && self.host.configuration.listsOnTrackers ? "Listing…" : "Listed while your server's on")
        .foregroundStyle(.secondary)
    }
  }

  /// Adds what's typed, as "host" or "host:port".
  private func addTracker() {
    let typed = self.newTracker.trimmingCharacters(in: .whitespaces)
    guard !typed.isEmpty, self.host.configuration.trackers.count < HotlineServerConfiguration.maxTrackers else {
      return
    }
    var tracker = HotlineServerConfiguration.Tracker(host: typed)
    if let colon = typed.lastIndex(of: ":"), let port = UInt16(typed[typed.index(after: colon)...]) {
      tracker = HotlineServerConfiguration.Tracker(host: String(typed[..<colon]), port: port)
    }
    self.host.update { $0.trackers.append(tracker) }
    self.newTracker = ""
  }
}

// MARK: - Messages

/// A message from the server to one person.
struct HostMessageSheet: View {
  let name: String
  let send: (String) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var text = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Message \(self.name)")
        .font(.headline)
      TextField("Message", text: self.$text, prompt: Text("They'll see it from the server."), axis: .vertical)
        .lineLimit(3...6)
        .labelsHidden()
    }
    .padding(20)
    .frame(width: 380)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          self.dismiss()
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Send") {
          self.send(self.text)
          self.dismiss()
        }
        .disabled(self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
  }
}

// MARK: - Moving

/// Exporting the server to one file, locked with a password.
struct HostExportSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss
  @State private var password = ""
  @State private var again = ""
  @State private var problem: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HostSheetHeader(title: "Export Your Server", explanation: "Everything but your shared files goes in one file, locked with a password, as your server's key is in it. You'll need the password to import it on another Mac.")
      SecureField("Password", text: self.$password)
      SecureField("Password Again", text: self.$again)
      if let problem = self.problem {
        Text(problem)
          .foregroundStyle(.red)
      }
    }
    .padding(20)
    .frame(width: 400)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          self.dismiss()
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Export…") {
          self.export()
        }
        .disabled(self.password.isEmpty || self.password != self.again)
      }
    }
  }

  /// Asks for Touch ID or the Mac's password first, as what's exported is the server's key and
  /// accounts, then where it goes.
  private func export() {
    Task {
      guard await HostOwnerCheck.ask("export your server, with its accounts and key") else {
        return
      }
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "\(self.host.configuration.name).hotlineserver"
      panel.allowedContentTypes = [UTType(filenameExtension: "hotlineserver") ?? .data]
      guard panel.runModal() == .OK, let url = panel.url else {
        return
      }
      do {
        try await self.host.export(to: url, password: self.password)
        self.dismiss()
      } catch {
        self.problem = "Your server couldn't be exported: \(error.localizedDescription)"
      }
    }
  }
}

/// Replacing this server with one exported from another Mac.
struct HostImportSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss
  @State private var file: URL?
  @State private var password = ""
  @State private var problem: String?
  @State private var confirming = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HostSheetHeader(title: "Import a Server", explanation: "The server you import takes the place of this one: its settings, accounts, bans, activity, banners, key, board and news. What's here now is kept beside it in its folder. Your server stops while it's imported.")
      LabeledContent("File") {
        HStack {
          Text(self.file?.lastPathComponent ?? "None")
            .foregroundStyle(.secondary)
          Button("Choose…") {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [UTType(filenameExtension: "hotlineserver") ?? .data]
            if panel.runModal() == .OK {
              self.file = panel.url
            }
          }
        }
      }
      SecureField("Password", text: self.$password)
      if let problem = self.problem {
        Text(problem)
          .foregroundStyle(.red)
      }
    }
    .padding(20)
    .frame(width: 400)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          self.dismiss()
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Import…") {
          self.confirming = true
        }
        .disabled(self.file == nil || self.password.isEmpty)
      }
    }
    // Asked first, as it's this server that goes, then Touch ID or the Mac's password, as the
    // Mac asks for something like this.
    .alert("Replace your server with this backup?", isPresented: self.$confirming) {
      Button("Replace", role: .destructive) {
        Task {
          guard await HostOwnerCheck.ask("replace your server with a backup") else {
            return
          }
          await self.importServer()
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Its settings, accounts, bans, activity, banners, key, board and news take the place of this server’s. Your server stops while it’s imported, and what’s here now is kept beside it in its folder.")
    }
  }

  private func importServer() async {
    guard let file = self.file else {
      return
    }
    let accessing = file.startAccessingSecurityScopedResource()
    defer {
      if accessing {
        file.stopAccessingSecurityScopedResource()
      }
    }
    do {
      try await self.host.importServer(from: file, password: self.password)
      self.dismiss()
    } catch HotlineServerArchive.Failure.wrongPassword {
      self.problem = "That isn't the password it was exported with."
    } catch {
      self.problem = "That server couldn't be imported: \(error.localizedDescription)"
    }
  }
}

// MARK: - Pieces

/// A sheet's title, and what it's for.
struct HostSheetHeader: View {
  let title: String
  let explanation: String

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(self.title)
        .font(.headline)
      Text(self.explanation)
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// A space on your server, like its message board or news, as the top of its page has it: what
/// it's called and what it's for, with the big switch that turns all of it on and off, and while
/// guests can come in, what they can do there, with the way to change that, as the cards under it
/// are drawn.
struct HostSpaceCard: View {
  let host: ServerHost
  /// Its name, which the switch is named for, as System Settings names a feature's, and what it's
  /// for, in a line.
  let title: String
  let line: String
  let isOn: Binding<Bool>
  /// What it says guests can do there, from what their account allows.
  let guests: (HotlineUserAccessOptions) -> String

  @State private var guestAccount: HotlineAccount?
  @State private var editingGuests: HotlineAccount?

  /// How far in its words are from its edges, as a post's are.
  private static let inset = NSSize(width: 20, height: 12)

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text(self.title)
          // As small as the line under a form's row is, on every other page.
          Text(self.line)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 8)
        // Big, as the switch for the whole of it, as file sharing's is.
        Toggle(self.title, isOn: self.isOn)
          .toggleStyle(.switch)
          .labelsHidden()
          .controlSize(.regular)
      }
      .padding(.horizontal, Self.inset.width)
      .padding(.vertical, Self.inset.height)

      // What anyone at all can do there, while guests can come in.
      if self.host.configuration.allowsGuests {
        // In from both ends, as a form's lines between rows are.
        Divider()
          .padding(.horizontal, Self.inset.width)
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Guests")
            Text(self.guestAccount.map { self.guests($0.access) } ?? " ")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
          Spacer(minLength: 8)
          Button("Edit…") {
            self.editingGuests = self.guestAccount
          }
          .disabled(self.guestAccount == nil)
          .help("Change What Guests Can Do")
        }
        .padding(.horizontal, Self.inset.width)
        .padding(.vertical, Self.inset.height)
      }
    }
    .serverBackground(.post)
    .clipShape(.rect(cornerRadius: 12))
    .shadow(color: .black.opacity(0.08), radius: 2, x: 0, y: 1)
    .task(id: self.host.accountsVersion) {
      self.guestAccount = await self.host.guestAccount()
    }
    .sheet(item: self.$editingGuests) { account in
      AccountDetailsView(account: account) { saved in
        self.guestAccount = saved
        self.editingGuests = nil
      }
      .environment(\.accountManager, self.host)
      .frame(width: 480)
      .frame(minHeight: 300, idealHeight: 400)
      .presentationSizing(.fitted)
    }
  }
}

/// What guests can do with part of your server, while they can come in, as their account says,
/// with the way to change that, which Accounts has too, as guests are anyone at all: "Can download
/// and upload to upload folders".
struct HostGuestsRow: View {
  let host: ServerHost
  /// What it says they can do there, from what their account allows.
  let summary: (HotlineUserAccessOptions) -> String

  @State private var guests: HotlineAccount?
  @State private var editing: HotlineAccount?

  var body: some View {
    if self.host.configuration.allowsGuests {
      HostControlRow {
        Text("Guests")
        // A line's room kept while it's read, so nothing moves once it is.
        Text(self.guests.map { self.summary($0.access) } ?? " ")
      } controls: {
        Button("Edit…") {
          self.editing = self.guests
        }
        .disabled(self.guests == nil)
        .help("Change What Guests Can Do")
      }
      .task(id: self.host.accountsVersion) {
        self.guests = await self.host.guestAccount()
      }
      .sheet(item: self.$editing) { account in
        AccountDetailsView(account: account) { saved in
          self.guests = saved
          self.editing = nil
        }
        .environment(\.accountManager, self.host)
        .frame(width: 480)
        .frame(minHeight: 300, idealHeight: 400)
        .presentationSizing(.fitted)
      }
    }
  }
}

/// What guests can do, as the Guests rows say it, for each part of your server.
enum HostGuestAccess {
  // Every page's says it the same way: what guests can do there, naming what it's done to, then
  // what they can't, of the two things the page is for, as "Can read the board, but not post".

  /// With files: "Can download files and upload to upload folders", or "Can download files, but
  /// not upload", and anything more they can do, as renaming or deleting files.
  static func files(_ access: HotlineUserAccessOptions) -> String {
    let downloads = access.contains(.canDownloadFiles)
    // What's done to files, in one list, as "download, rename and delete files".
    var verbs: [String] = downloads ? ["download"] : []
    let kinds: [(String, HotlineUserAccessOptions)] = [
      ("rename", [.canRenameFiles, .canRenameFolders]),
      ("move", [.canMoveFiles, .canMoveFolders]),
      ("delete", [.canDeleteFiles, .canDeleteFolders]),
    ]
    verbs += kinds.filter { !access.isDisjoint(with: $0.1) }.map(\.0)
    var can: [String] = verbs.isEmpty ? [] : [Self.list(verbs) + " files"]
    let uploads = access.contains(.canUploadAnywhere) || access.contains(.canUploadFiles)
    if access.contains(.canUploadAnywhere) {
      can.append("upload anywhere")
    } else if uploads {
      can.append("upload to upload folders")
    }
    if access.contains(.canViewDropBoxes) {
      can.append("see inside drop boxes")
    }
    let cannot = [downloads ? nil : "download", uploads ? nil : "upload"].compactMap { $0 }
    guard !can.isEmpty else {
      return "Can browse files, but not download or upload"
    }
    return "Can " + Self.list(can) + (cannot.isEmpty ? "" : ", but not " + cannot.joined(separator: " or "))
  }

  /// With the message board: "Can read and post to the board", or "Can read the board, but not
  /// post". Hotline has one permission for reading the board and news, and one for posting to
  /// them, as the account editor says.
  static func board(_ access: HotlineUserAccessOptions) -> String {
    switch (access.contains(.canReadMessageBoard), access.contains(.canPostMessageBoard)) {
    case (true, true): "Can read and post to the board"
    case (true, false): "Can read the board, but not post"
    case (false, true): "Can post to the board, but not read it"
    case (false, false): "Can't read or post to the board"
    }
  }

  /// With news: "Can read and post articles", or "Can read articles, but not post", and anything
  /// more they can do, as deleting articles, or making and deleting topics.
  static func news(_ access: HotlineUserAccessOptions) -> String {
    let reads = access.contains(.canReadMessageBoard)
    let posts = access.contains(.canPostMessageBoard)
    var verbs: [String] = []
    if reads {
      verbs.append("read")
    }
    if posts {
      verbs.append("post")
    }
    if access.contains(.canDeleteNewsArticles) {
      verbs.append("delete")
    }
    var can: [String] = verbs.isEmpty ? [] : [Self.list(verbs) + " articles"]
    if !access.isDisjoint(with: [.canCreateNewsCategories, .canCreateNewsFolders, .canDeleteNewsCategories, .canDeleteNewsFolders]) {
      can.append("make and delete topics")
    }
    let cannot = [reads ? nil : "read", posts ? nil : "post"].compactMap { $0 }
    guard !can.isEmpty else {
      return "Can't read or post articles"
    }
    var line = "Can " + can.joined(separator: ", and ")
    if !cannot.isEmpty {
      // Articles, as they're what's read and posted, named when nothing's been said of them yet.
      line += ", but not " + cannot.joined(separator: " or ") + (verbs.isEmpty ? " articles" : reads ? "" : " them")
    }
    return line
  }

  /// "a", "a and b", "a, b and c".
  private static func list(_ items: [String]) -> String {
    guard items.count > 1 else {
      return items.first ?? ""
    }
    return items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
  }
}

/// A form section's footnote.
struct HostFootnote: View {
  let text: String

  init(_ text: String) {
    self.text = text
  }

  var body: some View {
    Text(self.text)
      .font(.footnote)
      .foregroundStyle(.secondary)
  }
}

/// The + and − under a list, for adding to it and removing what's selected.
private struct HostListButtons: View {
  let canRemove: Bool
  let add: () -> Void
  let remove: () -> Void

  var body: some View {
    HStack(spacing: 4) {
      Button(action: self.add) {
        Image(systemName: "plus")
          .frame(width: 14, height: 14)
      }
      .help("Add")
      Button(action: self.remove) {
        Image(systemName: "minus")
          .frame(width: 14, height: 14)
      }
      .disabled(!self.canRemove)
      .help("Remove")
    }
  }
}
#endif
