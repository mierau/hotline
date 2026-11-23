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

  private static let inset = NSSize(width: 8, height: 6)

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HostSheetHeader(title: "Agreement", explanation: "Everyone's shown this before they join, and agrees to it to come in. Leave it empty to let people straight in.")

      Picker("Show", selection: self.$previewing) {
        Text("Write")
          .tag(false)
        Text("Preview")
          .tag(true)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()

      // Both stay, so what's being written keeps its place, and its undo.
      ZStack {
        PostEditor(text: self.$text, controller: self.editor, inset: Self.inset)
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
            MarkdownText(text: self.text, inset: NSSize(width: 12, height: 12))
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .background(.background)
        }
      }
      .clipShape(.rect(cornerRadius: 6))
      .overlay {
        RoundedRectangle(cornerRadius: 6)
          .strokeBorder(.separator)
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

// MARK: - Banners

/// The server's banners: none, one, or several shown in turn, each made to fit from a picture.
struct HostBannersSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss
  @State private var selection: UUID?
  @State private var choosing = false

  /// How often they can change, from a minute to an hour.
  static let intervals: [(name: String, interval: Duration)] = [
    ("Minute", .seconds(60)), ("5 Minutes", .seconds(300)), ("15 Minutes", .seconds(900)),
    ("30 Minutes", .seconds(1_800)), ("Hour", .seconds(3_600)),
  ]

  /// How often, as the choices put it, as "5 Minutes".
  static func intervalName(_ interval: Duration) -> String {
    if let choice = self.intervals.first(where: { $0.interval == interval }) {
      return choice.name
    }
    return interval.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
  }

  var body: some View {
    let banners = self.host.configuration.banners
    VStack(alignment: .leading, spacing: 12) {
      HostSheetHeader(title: "Banner", explanation: "Shown at the top of everyone's window. Banners are 468 × 60: Hotline scales and crops pictures to fill that, from the middle, and keeps animated ones moving. Drag them to change their order.")

      List(selection: self.$selection) {
        ForEach(banners) { banner in
          HStack(spacing: 10) {
            HostBannerPreview(url: self.host.bannerURL(banner))
              .frame(width: 234, height: 30)
              .clipShape(.rect(cornerRadius: 3))
            Text(banner.name)
              .lineLimit(1)
              .truncationMode(.middle)
              .foregroundStyle(.secondary)
          }
          .padding(.vertical, 2)
          .tag(banner.id)
          .contextMenu {
            Button("Remove") {
              self.host.removeBanner(banner)
            }
          }
        }
        .onMove { offsets, destination in
          self.host.moveBanners(from: offsets, to: destination)
        }
      }
      .listStyle(.bordered)
      .alternatingRowBackgrounds()
      .overlay {
        if banners.isEmpty {
          Text("No banners, so people see Hotline's own.")
            .foregroundStyle(.secondary)
        }
      }
      .frame(height: 200)

      HStack {
        HostListButtons(canRemove: self.selection != nil) {
          self.choosing = true
        } remove: {
          if let banner = banners.first(where: { $0.id == self.selection }) {
            self.host.removeBanner(banner)
            self.selection = nil
          }
        }
        Spacer()
        if banners.count > 1 {
          Picker("Change every", selection: self.host.binding(\.bannerInterval)) {
            ForEach(Self.intervals, id: \.interval) { choice in
              Text(choice.name)
                .tag(choice.interval)
            }
            if !Self.intervals.contains(where: { $0.interval == self.host.configuration.bannerInterval }) {
              Text(Self.intervalName(self.host.configuration.bannerInterval))
                .tag(self.host.configuration.bannerInterval)
            }
          }
          .fixedSize()
        }
      }
    }
    .padding(20)
    .frame(width: 500)
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.dismiss()
        }
      }
    }
    .fileImporter(isPresented: self.$choosing, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
      if case .success(let urls) = result {
        Task {
          await self.host.addBanners(from: urls)
        }
      }
    }
  }
}

/// A banner as it's sent, read from where it's kept.
struct HostBannerPreview: View {
  let url: URL

  @State private var image: NSImage?

  var body: some View {
    ZStack {
      Rectangle()
        .fill(.quaternary)
      if let image = self.image {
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

  private func export() {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "\(self.host.configuration.name).hotlineserver"
    panel.allowedContentTypes = [UTType(filenameExtension: "hotlineserver") ?? .data]
    guard panel.runModal() == .OK, let url = panel.url else {
      return
    }
    Task {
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

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HostSheetHeader(title: "Import a Server", explanation: "The server you import takes the place of this one: its settings, accounts, bans, activity, banners and key. What's here now is kept beside it in its folder. Your server turns off while it's imported.")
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
        Button("Import") {
          guard let file = self.file else {
            return
          }
          Task {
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
        .disabled(self.file == nil || self.password.isEmpty)
      }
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
