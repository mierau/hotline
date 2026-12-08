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

/// The trackers your server's listed on: directories of servers that people browse in Hotline to
/// find somewhere to join. Each is asked for its list as the sheet opens, and with Check Again, to
/// say by a light and a line whether it's up, and whether it lists your server. A tracker's added
/// in the list itself: + gives a row to type its address in, which is checked with Return, or as
/// the row's left, and kept once the tracker answers, so one that never does is gone as the sheet
/// closes. Its address is changed the same way, with Return or a double click. A password, for a
/// tracker that asks for one, is a step of its own, from the tracker's menu.
struct HostTrackersSheet: View {
  let host: ServerHost

  /// A row in the list: a tracker, or one being added or changed.
  enum Row: Hashable {
    case tracker(UUID)
    case draft(UUID)
  }

  @Environment(\.dismiss) private var dismiss
  @State private var drafts: HostTrackerDrafts
  @State private var selection: Row?
  /// The row being typed in.
  @FocusState private var typingIn: UUID?
  /// The tracker whose password is being set, and what's typed for it.
  @State private var passwordFor: HotlineServerConfiguration.Tracker?
  @State private var password = ""

  /// The trackers, with any being added or changed, as a test has them.
  init(host: ServerHost, drafts: HostTrackerDrafts? = nil) {
    self.host = host
    self._drafts = State(initialValue: drafts ?? HostTrackerDrafts())
  }

  var body: some View {
    let trackers = self.host.configuration.trackers
    let canAdd = trackers.count < HotlineServerConfiguration.maxTrackers
    VStack(alignment: .leading, spacing: 12) {
      HostSheetHeader(title: "Trackers", explanation: "Hotline trackers are independent server directories that Hotline servers can list themselves on so people can browse and find them. Your server will be automatically listed on each Hotline tracker you add.")

      List(selection: self.$selection) {
        ForEach(trackers) { tracker in
          if let draft = self.drafts.draft(changing: tracker.id) {
            self.draftRow(draft)
          } else {
            HostTrackerRow(tracker: tracker, check: self.host.trackerChecks[tracker.id], failure: self.failure(of: tracker))
              .tag(Row.tracker(tracker.id))
          }
        }
        ForEach(self.drafts.drafts.filter { $0.changing == nil }) { draft in
          self.draftRow(draft)
        }
      }
      .listStyle(.bordered)
      .alternatingRowBackgrounds()
      .overlay {
        if trackers.isEmpty, self.drafts.drafts.isEmpty {
          Text("No trackers yet")
            .foregroundStyle(.secondary)
        }
      }
      .frame(height: 200)
      .contextMenu(forSelectionType: Row.self) { rows in
        self.menu(for: rows)
      } primaryAction: { rows in
        if rows.count == 1, case .tracker(let id)? = rows.first {
          self.startChanging(id)
        }
      }
      .onDeleteCommand(perform: self.removeSelected)
      // Return changes the selected tracker's address, as it renames in the Finder.
      .onKeyPress(.return) {
        guard case .tracker(let id)? = self.selection else {
          return .ignored
        }
        self.startChanging(id)
        return .handled
      }
      // Checked as a row's left, as with Return, and gone, with nothing typed in it.
      .onChange(of: self.typingIn) { left, _ in
        if let left {
          self.commit(left, again: false)
        }
      }

      HStack(spacing: 8) {
        HStack(spacing: 4) {
          // Popular trackers, a click away, ticked once they're in the list, and below them, a row
          // to type any other in.
          Menu {
            Section("Popular Trackers") {
              ForEach(Tracker.popular, id: \.self) { address in
                let added = trackers.contains { $0.host.caseInsensitiveCompare(address) == .orderedSame && $0.port == HotlineServerConfiguration.Tracker.defaultPort }
                Toggle(address, isOn: Binding {
                  added
                } set: { on in
                  if on {
                    self.addPopular(address)
                  }
                })
                .disabled(added || !canAdd)
              }
            }
            Divider()
            Button("Add Tracker…", action: self.startAdding)
              .disabled(!canAdd)
          } label: {
            Image(systemName: "plus")
              .frame(width: 14, height: 14)
          }
          .menuStyle(.button)
          .menuIndicator(.hidden)
          .fixedSize()
          .help(canAdd ? "Add a tracker" : "Your server can be listed on up to \(HotlineServerConfiguration.maxTrackers) trackers")
          Button(action: self.removeSelected) {
            Image(systemName: "minus")
              .frame(width: 14, height: 14)
          }
          .disabled(self.selection == nil)
          .help("Remove")
        }
        Spacer(minLength: 8)
        Button("Check Again") {
          Task {
            await self.host.checkTrackers()
          }
        }
        .help("Ask each tracker whether it's up and listing your server")
        .disabled(trackers.isEmpty || trackers.contains { self.host.trackerChecks[$0.id] == .checking })
      }
    }
    .padding(20)
    .frame(width: 460)
    .task {
      await self.host.checkTrackers()
    }
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.dismiss()
        }
      }
    }
    .alert(self.passwordFor.map { "Password for \($0.address)" } ?? "", isPresented: Binding {
      self.passwordFor != nil
    } set: { shown in
      if !shown {
        self.passwordFor = nil
      }
    }) {
      SecureField("Password", text: self.$password)
      Button("Save") {
        if let tracker = self.passwordFor {
          self.host.setTrackerPassword(self.password, for: tracker.id)
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Only for a tracker that lists servers that know its password.")
    }
  }

  private func draftRow(_ draft: HostTrackerDrafts.Draft) -> some View {
    HostTrackerDraftRow(draft: draft, address: self.drafts.binding(for: draft.id), typingIn: self.$typingIn) {
      self.commit(draft.id, again: true)
    } cancel: {
      self.drafts.remove(draft.id)
      self.selection = draft.changing.map(Row.tracker)
    }
    .tag(Row.draft(draft.id))
  }

  /// A tracker's menu: checking it, changing its address or password, copying its address, and
  /// taking it off.
  @ViewBuilder
  private func menu(for rows: Set<Row>) -> some View {
    if rows.count == 1, case .tracker(let id)? = rows.first, let tracker = self.host.configuration.trackers.first(where: { $0.id == id }) {
      Button("Check Again") {
        Task {
          await self.host.checkTrackers(only: [id])
        }
      }
      Button("Edit Address") {
        self.startChanging(id)
      }
      Button(tracker.password.isEmpty ? "Set Password…" : "Change Password…") {
        self.password = tracker.password
        self.passwordFor = tracker
      }
      if !tracker.password.isEmpty {
        Button("Remove Password") {
          self.host.setTrackerPassword("", for: id)
        }
      }
      Button("Copy Address") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(tracker.address, forType: .string)
      }
      Divider()
      Button("Remove") {
        self.remove(id)
      }
    }
  }

  /// A popular tracker, added at once, on the usual port, and asked whether it's up.
  private func addPopular(_ address: String) {
    let tracker = HotlineServerConfiguration.Tracker(host: address)
    self.host.saveTracker(tracker, check: .checking)
    self.selection = .tracker(tracker.id)
    Task {
      await self.host.checkTrackers(only: [tracker.id])
    }
  }

  /// Add Tracker…: a row to type a new tracker's address in, or the empty one there is, with the
  /// keys.
  private func startAdding() {
    let id = self.drafts.start()
    self.selection = .draft(id)
    // Once the row's there to take them.
    Task { @MainActor in
      self.typingIn = id
    }
  }

  /// Return, a double click, or Edit Address: a tracker's address in a row to change it.
  private func startChanging(_ id: UUID) {
    guard let tracker = self.host.configuration.trackers.first(where: { $0.id == id }) else {
      return
    }
    let draft = self.drafts.change(tracker)
    self.selection = .draft(draft)
    Task { @MainActor in
      self.typingIn = draft
    }
  }

  /// −, or Delete: the selected tracker taken off, or the row being typed in gone.
  private func removeSelected() {
    switch self.selection {
    case .tracker(let id)?:
      self.remove(id)
    case .draft(let id)?:
      let changing = self.drafts.drafts.first { $0.id == id }?.changing
      self.drafts.remove(id)
      self.selection = changing.map(Row.tracker)
    case nil:
      NSSound.beep()
    }
  }

  private func remove(_ id: UUID) {
    self.host.removeTracker(id)
    if self.selection == .tracker(id) {
      self.selection = nil
    }
  }

  /// Checks what's typed in a row, and keeps it once the tracker answers, selected in the row's
  /// place. `again` tries what's typed even when it was just tried, as Return does.
  private func commit(_ id: UUID, again: Bool) {
    Task {
      guard let tracker = await self.drafts.commit(id, host: self.host, again: again) else {
        return
      }
      if self.selection == .draft(id) || self.selection == nil {
        self.selection = .tracker(tracker)
      }
    }
  }

  /// Why listing your server on a tracker failed, which is said before how it answered.
  private func failure(of tracker: HotlineServerConfiguration.Tracker) -> String? {
    if case .failed(let reason)? = self.host.trackerResults[tracker.id] {
      return reason
    }
    return nil
  }
}

/// A tracker, as its row says it: the tracker icon, its address, a lock when it has a password,
/// and under it, a light and how it answered when it was asked for its list, or why listing your
/// server on it failed.
private struct HostTrackerRow: View {
  let tracker: HotlineServerConfiguration.Tracker
  let check: HostTrackerCheck?
  let failure: String?

  var body: some View {
    HStack(spacing: 8) {
      HostTrackerIcon()
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 4) {
          Text(self.tracker.address)
            .lineLimit(1)
            .truncationMode(.middle)
          if !self.tracker.password.isEmpty {
            Image(systemName: "lock.fill")
              .font(.caption2)
              .foregroundStyle(.secondary)
              .help("Listed with a password")
              .accessibilityLabel("Password")
          }
        }
        HStack(spacing: 5) {
          HostTrackerLight(check: self.check, failed: self.failure != nil)
          HostTrackerStatus(check: self.check, failure: self.failure)
        }
        .font(.caption)
      }
    }
    .padding(.vertical, 2)
  }
}

/// The tracker icon, as the Servers window shows trackers.
private struct HostTrackerIcon: View {
  var body: some View {
    Image("Tracker")
      .resizable()
      .scaledToFit()
      .frame(width: 16, height: 16)
      .accessibilityHidden(true)
  }
}

/// How a tracker is, as its row says it: why listing your server on it failed, or how it answered
/// when it was asked for its list, as "Online, listing your server and 76 more".
private struct HostTrackerStatus: View {
  let check: HostTrackerCheck?
  let failure: String?

  var body: some View {
    if let failure = self.failure {
      Text(failure)
        .foregroundStyle(.red)
    } else {
      switch self.check {
      case .checking?, nil:
        Text("Checking…")
          .foregroundStyle(.secondary)
      case .offline(let reason)?:
        Text(reason)
          .foregroundStyle(.red)
      case .online(let servers, true)?:
        Text(servers <= 1 ? "Online, listing your server" : "Online, listing your server and \((servers - 1).formatted()) more")
          .foregroundStyle(.secondary)
      case .online(_, false)?:
        Text("Online, but your server isn't listed yet")
          .foregroundStyle(.orange)
      case .online(let servers, nil)?:
        Text(servers == 1 ? "Online, listing 1 server. Yours is listed while it's on." : "Online, listing \(servers.formatted()) servers. Yours is listed while it's on.")
          .foregroundStyle(.secondary)
      }
    }
  }
}

/// A tracker being added or changed, as its row has it: the tracker icon, a field for its address,
/// and under it, that it's being checked, or why it couldn't be kept. Escape leaves it as it was.
private struct HostTrackerDraftRow: View {
  let draft: HostTrackerDrafts.Draft
  @Binding var address: String
  var typingIn: FocusState<UUID?>.Binding
  let submit: () -> Void
  let cancel: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      HostTrackerIcon()
      VStack(alignment: .leading, spacing: 3) {
        TextField("Tracker", text: self.$address, prompt: Text("Tracker address"))
          .labelsHidden()
          .textFieldStyle(.roundedBorder)
          .focused(self.typingIn, equals: self.draft.id)
          .disabled(self.draft.isChecking)
          .onSubmit(self.submit)
          .onExitCommand(perform: self.cancel)
        Group {
          if self.draft.isChecking {
            HStack(spacing: 5) {
              ProgressView()
                .controlSize(.mini)
              Text("Checking…")
            }
            .foregroundStyle(.secondary)
          } else if let problem = self.draft.problem {
            HStack(spacing: 5) {
              HostTrackerLight(check: nil, failed: true)
              Text(problem)
                .foregroundStyle(.red)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
        .font(.caption)
      }
    }
    .padding(.vertical, 2)
  }
}

/// Trackers being added or changed in the Trackers sheet, as rows to type in, before each answers:
/// what's typed, whether it's being checked, and why it couldn't be kept. A tracker's kept once it
/// answers, so rows left are gone as the sheet closes, and a tracker being changed stays as it was.
@MainActor @Observable
final class HostTrackerDrafts {
  struct Draft: Identifiable, Equatable {
    let id = UUID()
    /// The tracker it changes, or nil, for a new one.
    var changing: UUID?
    var address = ""
    var isChecking = false
    var problem: String?
    /// What was tried last, which isn't tried again as the row's left, until it's changed.
    var tried: String?
  }

  private(set) var drafts: [Draft] = []

  /// A new row to type in, or the empty one there is.
  func start() -> UUID {
    if let empty = self.drafts.first(where: { $0.changing == nil && $0.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.isChecking }) {
      return empty.id
    }
    let draft = Draft()
    self.drafts.append(draft)
    return draft.id
  }

  /// A row to change a tracker's address in, with its address in it, or the one there is.
  func change(_ tracker: HotlineServerConfiguration.Tracker) -> UUID {
    if let draft = self.draft(changing: tracker.id) {
      return draft.id
    }
    var draft = Draft()
    draft.changing = tracker.id
    draft.address = tracker.address
    self.drafts.append(draft)
    return draft.id
  }

  func draft(changing id: UUID) -> Draft? {
    self.drafts.first { $0.changing == id }
  }

  func remove(_ id: UUID) {
    self.drafts.removeAll { $0.id == id }
  }

  /// What's typed in a row, for its field.
  func binding(for id: UUID) -> Binding<String> {
    Binding {
      self.drafts.first { $0.id == id }?.address ?? ""
    } set: { typed in
      self.type(typed, in: id)
    }
  }

  /// Types in a row, which clears why it couldn't be kept, as that was of what was there.
  func type(_ typed: String, in id: UUID) {
    guard let index = self.drafts.firstIndex(where: { $0.id == id }), self.drafts[index].address != typed else {
      return
    }
    self.drafts[index].address = typed
    self.drafts[index].problem = nil
    self.drafts[index].tried = nil
  }

  /// Checks the tracker typed in a row and, once it answers, adds it, or changes the one the row's
  /// for, keeping its password, and takes the row away, giving back the tracker's id. Or keeps why
  /// it couldn't be, for the row to say. A row with nothing typed is taken away, as is one changing
  /// a tracker to the address it has. What was tried last isn't tried again, unless it's `again`.
  func commit(_ id: UUID, host: ServerHost, again: Bool = true) async -> UUID? {
    guard let index = self.drafts.firstIndex(where: { $0.id == id }), !self.drafts[index].isChecking else {
      return nil
    }
    let draft = self.drafts[index]
    let typed = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
    let trackers = host.configuration.trackers
    let changing = draft.changing.flatMap { changing in trackers.first { $0.id == changing } }
    guard !typed.isEmpty else {
      self.remove(id)
      return nil
    }
    guard again || typed != draft.tried else {
      return nil
    }
    self.drafts[index].tried = typed
    guard let address = HotlineServerConfiguration.Tracker.parse(typed) else {
      self.drafts[index].problem = "That isn't a valid address."
      return nil
    }
    func isAt(_ tracker: HotlineServerConfiguration.Tracker) -> Bool {
      tracker.host.caseInsensitiveCompare(address.host) == .orderedSame && tracker.port == address.port
    }
    if let changing, isAt(changing) {
      self.remove(id)
      return changing.id
    }
    guard !trackers.contains(where: { $0.id != changing?.id && isAt($0) }) else {
      self.drafts[index].problem = "It's already in the list."
      return nil
    }
    guard changing != nil || trackers.count < HotlineServerConfiguration.maxTrackers else {
      self.drafts[index].problem = "Your server can be listed on up to \(HotlineServerConfiguration.maxTrackers) trackers."
      return nil
    }
    var tracker = changing ?? HotlineServerConfiguration.Tracker(host: address.host, port: address.port)
    tracker.host = address.host
    tracker.port = address.port
    self.drafts[index].isChecking = true
    self.drafts[index].problem = nil
    let check = await host.checkTracker(tracker)
    // Taken away while it was checked, as with Escape.
    guard let index = self.drafts.firstIndex(where: { $0.id == id }) else {
      return nil
    }
    self.drafts[index].isChecking = false
    guard case .online = check else {
      if case .offline(let reason) = check {
        self.drafts[index].problem = reason
      }
      return nil
    }
    host.saveTracker(tracker, check: check)
    self.remove(id)
    return tracker.id
  }
}

/// A tracker's light: green while it's online and listing your server or would, orange when it
/// isn't listing yours yet, red when it isn't answering, or listing yours failed, and gray as it's
/// asked.
private struct HostTrackerLight: View {
  let check: HostTrackerCheck?
  let failed: Bool

  var body: some View {
    Circle()
      .fill(self.color)
      .frame(width: 7, height: 7)
      .accessibilityLabel(self.label)
  }

  private var color: Color {
    guard !self.failed else {
      return .red
    }
    switch self.check {
    case .online(_, false)?:
      return .orange
    case .online?:
      return .green
    case .offline?:
      return .red
    case .checking?, nil:
      return .gray.opacity(0.5)
    }
  }

  private var label: String {
    if self.failed {
      return "Not working"
    }
    switch self.check {
    case .online?:
      return "Online"
    case .offline?:
      return "Not responding"
    case .checking?, nil:
      return "Checking"
    }
  }
}

// MARK: - Banned

/// Everyone banned from your server, and every range of addresses, the newest first: who, why,
/// for how long, by whom, and when, to let back in, one or several at once, with + to ban an
/// address or a range by hand, in a header as Accounts has.
struct HostBansSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss
  @Environment(\.headerDrawsGlass) private var drawsGlass
  @State private var bans: [HotlineServerBan] = []
  @State private var selection: Set<HotlineServerBan.ID> = []
  @State private var addingBan = false

  var body: some View {
    // Ends shown as they come nearer, and those whose time is up gone, as the minutes pass.
    TimelineView(.everyMinute) { context in
      let shown = self.bans.filter { $0.expires.map { $0 > context.date } ?? true }
      VStack(spacing: 8) {
        self.header(count: shown.count)
          .padding(.horizontal, 16)
          .padding(.top, 20)
        List(selection: self.$selection) {
          ForEach(shown) { ban in
            HostBanRow(ban: ban, now: context.date)
              .tag(ban.id)
          }
        }
        // Not behind the note that there's none.
        .alternatingRowBackgrounds(shown.isEmpty ? .disabled : .enabled)
        .contextMenu(forSelectionType: HotlineServerBan.ID.self) { ids in
          if !ids.isEmpty {
            Button(ids.count == 1 ? "Lift Ban" : "Lift \(ids.count) Bans") {
              self.lift(ids)
            }
            if ids.count == 1, let ban = self.bans.first(where: { ids.contains($0.id) }) {
              Button("Copy Address") {
                ServerHost.copy(ban.address)
              }
            }
          }
        }
        .onDeleteCommand {
          self.lift(self.selection)
        }
        .overlay {
          if shown.isEmpty {
            ContentUnavailableView {
              Label("Nobody Is Banned", systemImage: "nosign")
            } description: {
              Text("People you or your admins ban show up here.")
            }
          }
        }
      }
    }
    .listStyle(.inset)
    // Six before it scrolls, with Done under them still inside Settings.
    .frame(width: 520, height: 400)
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.dismiss()
        }
      }
    }
    .sheet(isPresented: self.$addingBan) {
      HostBanAddressSheet(host: self.host)
    }
    .task(id: self.host.bansVersion) {
      self.bans = await self.host.bans()
      self.selection.formIntersection(self.bans.map(\.id))
    }
  }

  /// What the sheet's for, and how many there are, with what can be done across from it, as
  /// Accounts has it: the selected ones lifted, and last, at the edge, in the accent, a new one.
  private func header(count: Int) -> some View {
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Banned")
          .font(.headline)
        Text("^[\(count) ban](inflect: true)")
          .font(.callout)
          .foregroundStyle(.secondary)
      }

      Spacer(minLength: 0)

      // Drawn together, as glass can't show the glass beside it.
      if self.drawsGlass {
        GlassEffectContainer(spacing: GlassHeaderButtonStyle.spacing) {
          self.headerButtons
        }
      } else {
        self.headerButtons
      }
    }
  }

  /// The selected ones lifted, and a new one.
  private var headerButtons: some View {
    HStack(spacing: GlassHeaderButtonStyle.spacing) {
      Button {
        self.lift(self.selection)
      } label: {
        Label(self.liftTitle, systemImage: "trash")
          .labelStyle(.iconOnly)
      }
      .buttonStyle(GlassHeaderButtonStyle())
      .disabled(self.selection.isEmpty)
      .help(self.liftTitle)

      Button {
        self.addingBan = true
      } label: {
        Label("Ban an Address", systemImage: "plus")
          .labelStyle(.iconOnly)
      }
      .buttonStyle(GlassHeaderButtonStyle(prominent: true))
      .help("Ban an Address")
    }
  }

  private var liftTitle: String {
    self.selection.count > 1 ? "Lift \(self.selection.count) Bans" : "Lift Ban"
  }

  /// Lifts these bans, at once in the list, and then on the server.
  private func lift(_ ids: Set<HotlineServerBan.ID>) {
    let lifting = self.bans.filter { ids.contains($0.id) }
    guard !lifting.isEmpty else {
      return
    }
    self.bans.removeAll { ids.contains($0.id) }
    self.selection.subtract(ids)
    Task {
      await self.host.liftBans(lifting)
    }
  }
}

/// One ban, as Banned lists it: who, or what addresses, with how long it lasts beside it, then why,
/// on a line of its own, when whoever banned them said, and then where they were, how many
/// addresses a range is, who banned them, and when.
private struct HostBanRow: View {
  let ban: HotlineServerBan
  let now: Date

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: self.symbol)
        .font(.title2)
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(.secondary)
        .frame(width: 26)
      VStack(alignment: .leading, spacing: 2) {
        HStack(alignment: .firstTextBaseline) {
          Text(self.title)
            .fontWeight(.medium)
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer(minLength: 8)
          Text(self.length)
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        if let reason = self.reason {
          Text(reason)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        Text(self.details)
          .font(.caption)
          .foregroundStyle(.tertiary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
    }
    .padding(.vertical, 4)
  }

  /// What kind of ban it is: someone, a range of addresses, or the server's own, for flooding.
  private var symbol: String {
    if self.ban.isForFlooding {
      return "exclamationmark.bubble"
    }
    // A network wider than one person's, as an IPv6 address is banned by its /64.
    if let range = self.ban.range, range.isIPv4 ? range.prefix < 32 : range.prefix < 64 {
      return "network"
    }
    return "person.crop.circle.badge.xmark"
  }

  /// Who it is, as they were named, or else the addresses.
  private var title: String {
    self.ban.name.flatMap { $0.isEmpty ? nil : $0 } ?? self.ban.address
  }

  /// Why, as whoever banned them said, or the server, for flooding.
  private var reason: String? {
    self.ban.reason ?? (self.ban.isForFlooding ? "Sent too much, too fast" : nil)
  }

  private var length: String {
    if let expires = self.ban.expires {
      return "Ends \(expires.formatted(.relative(presentation: .named)))"
    }
    return self.ban.isForNow ? "Until the server stops" : "Forever"
  }

  /// Where they were, if a name's shown above, how many addresses a range is, and who banned
  /// them, when: "203.0.113.7 · Banned by Ada 2 hours ago".
  private var details: String {
    var parts: [String] = []
    if self.ban.name?.isEmpty == false {
      parts.append(self.ban.address)
    }
    if let count = self.ban.range?.count, count > 1 {
      parts.append("\(count.formatted()) addresses")
    }
    let by = self.ban.bannedBy.map { "Banned by \($0)" } ?? (self.ban.isForFlooding ? "Banned automatically" : "Banned by you")
    // Not counting the seconds, which go by unseen between the minutes it's drawn on.
    let when = self.now.timeIntervalSince(self.ban.created) < 60 ? "just now" : self.ban.created.formatted(.relative(presentation: .named))
    parts.append("\(by) \(when)")
    return parts.joined(separator: " · ")
  }
}

/// Banning an address, or a range of them, by hand: what, for how long, and, if you like, a name
/// to know it by, and why, which anyone on from there is told as they're disconnected.
struct HostBanAddressSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss
  @State private var typed = ""
  @State private var name = ""
  @State private var reason = ""
  @State private var length: HotlineServerBan.Length = .forGood
  /// Why what was typed wasn't banned, once Ban was pressed.
  @State private var refusal: String?
  @State private var banning = false
  @FocusState private var typingAddress: Bool

  var body: some View {
    Form {
      Section {
        TextField("Address", text: self.$typed, prompt: Text("203.0.113.7 or 203.0.113.0/24"))
          .focused(self.$typingAddress)
        Picker("Duration", selection: self.$length) {
          ForEach(self.lengths, id: \.self) { length in
            Text(Self.title(of: length))
              .tag(length)
          }
        }
      } header: {
        HostSheetHeader(title: "Ban an Address", explanation: "Keep someone out by their address, or many people at once by a range of addresses.")
          .padding(.bottom, 4)
      } footer: {
        self.feedback
          .font(.footnote)
      }
      // Across the whole row, as a reason can be a sentence, and the name beside it to match.
      Section {
        TextField("Name", text: self.$name, prompt: Text("Name (optional)"))
          .labelsHidden()
        TextField("Reason", text: self.$reason, prompt: Text("Reason (optional)"), axis: .vertical)
          .lineLimit(1...4)
          .labelsHidden()
      } footer: {
        Text("Anyone on from there is disconnected, and told the reason.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    // As tall as what's in it, which a grouped form is by itself.
    .formStyle(.grouped)
    .frame(width: 440)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          self.dismiss()
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Ban", action: self.ban)
          .disabled(self.target == nil || self.banning)
      }
    }
    .onAppear {
      self.typingAddress = true
    }
    .onChange(of: self.typed) {
      self.refusal = nil
    }
    // Until the server stops is only while it's on.
    .onChange(of: self.host.isRunning) { _, running in
      if !running, self.length == .untilServerStops {
        self.length = .forGood
      }
    }
  }

  /// How long a ban can be for: until the server stops only while it's on, when that means
  /// anything.
  private var lengths: [HotlineServerBan.Length] {
    HotlineServerBan.Length.allCases.filter { $0 != .untilServerStops || self.host.isRunning }
  }

  static func title(of length: HotlineServerBan.Length) -> String {
    switch length {
    case .hour: "1 Hour"
    case .day: "1 Day"
    case .week: "1 Week"
    case .untilServerStops: "Until the Server Stops"
    case .forGood: "Forever"
    }
  }

  /// The addresses what's typed would ban, or nil while it isn't something to ban.
  private var target: HotlineServerAddressRange? {
    try? HotlineServerBan.target(of: self.typed).get()
  }

  /// What's typed would ban, and who it would disconnect, or why it can't be, or what to type.
  @ViewBuilder
  private var feedback: some View {
    let typed = self.typed.trimmingCharacters(in: .whitespaces)
    if let refusal = self.refusal {
      Text(refusal)
        .foregroundStyle(.red)
    } else if typed.isEmpty {
      Text("An address, like 203.0.113.7, or a range, like 203.0.113.0/24 or 203.0.113.*.")
        .foregroundStyle(.secondary)
    } else {
      switch HotlineServerBan.target(of: typed) {
      case .success(let range):
        Text(Self.covering(range, typed: typed, people: self.host.people))
          .foregroundStyle(.secondary)
      case .failure(let problem):
        Text(problem.localizedDescription)
          .foregroundStyle(.secondary)
      }
    }
  }

  /// What banning `range` does, as typed: which addresses it keeps out, and who on now it
  /// disconnects.
  static func covering(_ range: HotlineServerAddressRange, typed: String, people: [HotlineServerPerson]) -> String {
    var said = "Bans \(range.text)"
    if let count = range.count, count > 1 {
      said += ", \(count.formatted()) addresses"
    } else if !range.isIPv4, !typed.contains("/"), !range.isOneAddress {
      // An IPv6 address alone is banned with its network, as one person's is.
      said += ", the network that address is on"
    }
    let on = people.filter { range.contains($0.address) }
    switch on.count {
    case 0:
      return said + "."
    case 1:
      return said + ", and disconnects \(on[0].name)."
    default:
      return said + ", and disconnects \(on.count) people on from there."
    }
  }

  private func ban() {
    guard self.target != nil, !self.banning else {
      return
    }
    let typed = self.typed
    let name = self.name
    let reason = self.reason
    let length = self.length
    self.banning = true
    Task {
      do {
        try await self.host.ban(typed, name: name, reason: reason, for: length)
        self.dismiss()
      } catch let problem as HotlineServerBan.Problem {
        self.refusal = problem.localizedDescription
      } catch {
        self.refusal = "The ban couldn't be saved."
      }
      self.banning = false
    }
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
struct HostListButtons: View {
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
