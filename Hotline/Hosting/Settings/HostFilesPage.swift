#if os(macOS)
import AppKit
import SwiftUI

/// Sharing files: whether your server does, and from which folder, where people can upload, and
/// how many downloads and uploads go at once, and how fast. What each person can do with files is
/// up to their account.
struct HostFilesPage: View {
  let host: ServerHost

  /// Why a folder that was chosen can't be shared, to say so.
  @State private var refusal: String?
  @State private var uploadFolders: [ServerHost.UploadFolder] = []
  /// Goes up as Hotline comes forward, as after making a folder in Finder, so they're listed again.
  @State private var uploadFoldersVersion = 0
  @State private var showingTransfers = false
  @State private var showingLimits = false

  var body: some View {
    let files = self.host.configuration.files
    Form {
      Section {
        // Named for the page, as the message board's is, and as Wi-Fi's and Bluetooth's are in
        // System Settings, and big, as the switch for the whole of it, where a form's are small.
        Toggle(isOn: self.sharing) {
          Text("Files")
          Text("People can browse and download files from a folder you choose.")
        }
        .controlSize(.regular)
        if files.isOn {
          HostSharedFolderRow(host: self.host, choose: self.chooseFolder)
          // What anyone at all can do with it, once there's one, while guests can come in.
          if self.host.sharedFolder != nil {
            HostGuestsRow(host: self.host, summary: HostGuestAccess.files)
          }
        }
      }

      if files.isOn {
        // Where people can upload, which is any folder named for it. They're made and named in
        // Finder, from the folder row's Open.
        if self.host.sharedFolder != nil {
          Section {
            ForEach(self.uploadFolders) { folder in
              HostUploadFolderRow(folder: folder)
            }
            if self.uploadFolders.isEmpty {
              Text("No upload folders yet")
                .foregroundStyle(.secondary)
            }
          } header: {
            Text("Upload Folders")
          } footer: {
            HostFootnote("Folders whose names include “upload” or “drop box” take uploads. Only accounts with View Drop Boxes can see inside a drop box.")
          }
        }

        Section {
          HostDisclosureRow(help: "Show Transfers") {
            self.showingTransfers = true
          } label: {
            Text("Transfers")
            Text(self.transfersSummary)
          }
          HostDisclosureRow(help: "Change Limits") {
            self.showingLimits = true
          } label: {
            Text("Limits")
            Text(self.limitsSummary)
          }
        } footer: {
          HostFootnote("What people can download, upload and delete is set for each account in Accounts. Deleted files go to the Trash.")
        }
      }
    }
    .formStyle(.grouped)
    .navigationTitle("Files")
    .task(id: "\(self.host.sharedFolder?.path(percentEncoded: false) ?? "") \(self.uploadFoldersVersion)") {
      self.uploadFolders = await self.host.uploadFolders()
    }
    // Listed again as Hotline comes back from Finder, where they're made.
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      self.uploadFoldersVersion += 1
    }
    // What's going now, kept up to date while it's shown.
    .task {
      while !Task.isCancelled {
        await self.host.refreshTransfers()
        try? await Task.sleep(for: .seconds(1))
      }
    }
    .sheet(isPresented: self.$showingTransfers) {
      HostTransfersSheet(host: self.host)
    }
    .sheet(isPresented: self.$showingLimits) {
      HostTransferLimitsSheet(host: self.host)
    }
    .alert("Hotline can't share that folder.", isPresented: Binding {
      self.refusal != nil
    } set: { shown in
      if !shown {
        self.refusal = nil
      }
    }) {
      Button("OK") {}
    } message: {
      Text(self.refusal ?? "")
    }
  }

  /// Sharing on and off. On with no folder chosen yet, the folder's row says what it's for, with
  /// the way to choose one, rather than asking at once.
  private var sharing: Binding<Bool> {
    self.host.binding(\.files.isOn)
  }

  private var transfersSummary: String {
    let transfers = self.host.transfers
    guard self.host.isRunning else {
      return "None while your server is off"
    }
    let downloads = transfers.count { $0.direction == .download }
    let uploads = transfers.count - downloads
    switch (downloads, uploads) {
    case (0, 0):
      return "None"
    case (_, 0):
      return downloads == 1 ? "1 download" : "\(downloads) downloads"
    case (0, _):
      return uploads == 1 ? "1 upload" : "\(uploads) uploads"
    default:
      return (downloads == 1 ? "1 download" : "\(downloads) downloads") + ", " + (uploads == 1 ? "1 upload" : "\(uploads) uploads")
    }
  }

  /// How many downloads and uploads go at once, as the Limits row says it.
  private var limitsSummary: String {
    let files = self.host.configuration.files
    func count(_ number: Int, _ noun: String) -> String {
      switch number {
      case 0:
        "unlimited \(noun)s"
      case 1:
        "1 \(noun)"
      default:
        "\(number) \(noun)s"
      }
    }
    let summary = count(files.downloads.atOnce, "download") + " and " + count(files.uploads.atOnce, "upload") + " at a time"
    return summary.prefix(1).uppercased() + summary.dropFirst()
  }

  /// Asks for a folder to share, which can be a new one, and shares it.
  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Share"
    panel.message = "Choose a folder for your server to share."
    guard panel.runModal() == .OK, let url = panel.url else {
      return
    }
    Task {
      do {
        try await self.host.shareFolder(url)
      } catch {
        self.refusal = error.localizedDescription
      }
    }
  }
}

/// The folder that's shared: its icon, name and where it is, or that it can't be found, or that
/// none's chosen, with the way to open it in Finder, where folders for uploads are made, and to
/// choose another.
private struct HostSharedFolderRow: View {
  let host: ServerHost
  let choose: () -> Void

  /// The folder's own icon, looked up once, off the main thread, as a folder on a disk that's
  /// asleep can take a while to look at.
  @State private var icon: NSImage?

  var body: some View {
    // Laid out itself, centered, as a labeled row would put its buttons by the name's line, high
    // beside the icon and two lines.
    HStack(spacing: 10) {
      HStack(spacing: 8) {
        Image(nsImage: self.icon ?? Self.folderIcon)
          .resizable()
          .frame(width: 32, height: 32)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          if let name = self.host.sharedFolderName {
            Text(name)
          } else {
            Text("No shared folder chosen")
              .foregroundStyle(.secondary)
          }
          if let folder = self.host.sharedFolder {
            Text(ServerHost.shownPath(of: folder.deletingLastPathComponent()))
              .font(.callout)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          } else if self.host.sharedFolderName != nil, !self.host.isOpeningSharedFolder {
            Text("Can't be found")
              .font(.callout)
              .foregroundStyle(.orange)
          }
        }
      }
      Spacer(minLength: 0)
      if let folder = self.host.sharedFolder {
        Button("Open") {
          NSWorkspace.shared.open(folder)
        }
        .help("Open in Finder")
      }
      Button(self.host.sharedFolder == nil ? "Choose…" : "Change…", action: self.choose)
    }
    .contextMenu {
      if let folder = self.host.sharedFolder {
        Button("Show in Finder") {
          NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
      }
    }
    .task(id: self.host.sharedFolder) {
      guard let folder = self.host.sharedFolder else {
        self.icon = nil
        return
      }
      let path = folder.path(percentEncoded: false)
      self.icon = try? await HotlineServerWork.run { NSWorkspace.shared.icon(forFile: path) }
    }
  }

  private static let folderIcon = NSWorkspace.shared.icon(for: .folder)
}

/// A folder at the top of the shared folder that takes uploads, by its name and icon, with which
/// kind it is, and in its tooltip, who can upload and see inside, by the names the account editor
/// has for them. Their icons are Hotline's own: the folder with the arrow that people see for one
/// that takes uploads, and its red one, which says it's for admins, for a drop box.
private struct HostUploadFolderRow: View {
  let folder: ServerHost.UploadFolder

  var body: some View {
    LabeledContent {
      Text(self.folder.isDropBox ? "Drop box" : "Upload folder")
        .foregroundStyle(.secondary)
    } label: {
      Label {
        Text(self.folder.name)
      } icon: {
        Image(self.folder.isDropBox ? "Admin Drop Box" : "Drop Box")
          .resizable()
          .scaledToFit()
          .frame(width: 16, height: 16)
      }
    }
    .help(self.folder.isDropBox ? "Accounts with Upload Files can upload here, and only those with View Drop Boxes can see inside." : "Accounts with Upload Files can upload here, and everyone can see what's inside.")
  }
}

/// How many downloads and uploads go at once, and how fast, in a sheet of its own, as they're
/// rarely changed.
private struct HostTransferLimitsSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // In line with the sections' headings under it.
      Text("Limits")
        .font(.headline)
        .padding(.horizontal, 30)
        .padding(.top, 20)
      Form {
        HostTransferLimitsSection(title: "Downloads", noun: "downloads", limits: self.host.binding(\.files.downloads), footnote: "Downloads beyond these wait their turn.")
        HostTransferLimitsSection(title: "Uploads", noun: "uploads", limits: self.host.binding(\.files.uploads), footnote: "Uploads beyond these are turned away, to try again shortly.")
      }
      .formStyle(.grouped)
    }
    .frame(width: 460)
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.dismiss()
        }
      }
    }
  }
}

/// How many downloads or uploads go at once, and how fast, in all and for each person, each a
/// menu of sensible choices.
private struct HostTransferLimitsSection: View {
  let title: LocalizedStringKey
  /// What's limited, as "downloads", for the labels.
  let noun: String
  @Binding var limits: HotlineServerConfiguration.TransferLimits
  let footnote: String

  var body: some View {
    Section {
      Picker("Maximum simultaneous \(self.noun)", selection: self.$limits.atOnce) {
        Self.counts(including: self.limits.atOnce)
      }
      Picker("Maximum simultaneous \(self.noun) per person", selection: self.$limits.atOncePerPerson) {
        Self.counts(including: self.limits.atOncePerPerson)
      }
      Picker("Total speed limit", selection: self.$limits.bytesPerSecond) {
        Self.speeds(including: self.limits.bytesPerSecond)
      }
      Picker("Speed limit per person", selection: self.$limits.bytesPerSecondPerPerson) {
        Self.speeds(including: self.limits.bytesPerSecondPerPerson)
      }
    } header: {
      Text(self.title)
    } footer: {
      HostFootnote(self.footnote)
    }
  }

  /// How many at once, unlimited last, with `current` among them, if it's set to another.
  @ViewBuilder
  private static func counts(including current: Int) -> some View {
    let choices = [1, 2, 3, 4, 5, 10, 20, 50]
    ForEach(choices, id: \.self) { count in
      Text(verbatim: String(count))
        .tag(count)
    }
    if current != 0, !choices.contains(current) {
      Text(verbatim: String(current))
        .tag(current)
    }
    Text("Unlimited")
      .tag(0)
  }

  /// How fast, from unlimited, then 64 KB a second to 10 MB, with `current` among them, if it's set
  /// to another.
  @ViewBuilder
  private static func speeds(including current: Int) -> some View {
    let choices = [64_000, 128_000, 256_000, 512_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000]
    Text("Unlimited")
      .tag(0)
    ForEach(choices, id: \.self) { speed in
      Text(Self.speedName(speed))
        .tag(speed)
    }
    if current != 0, !choices.contains(current) {
      Text(Self.speedName(current))
        .tag(current)
    }
  }

  static func speedName(_ bytesPerSecond: Int) -> String {
    Int64(bytesPerSecond).formatted(.byteCount(style: .file)) + "/s"
  }
}
#endif
