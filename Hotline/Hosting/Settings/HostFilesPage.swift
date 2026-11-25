#if os(macOS)
import AppKit
import SwiftUI

/// Sharing files: whether your server does, and from which folder, whether people can upload and
/// change them, where uploads go, and how many downloads and uploads go at once, and how fast.
struct HostFilesPage: View {
  let host: ServerHost

  /// Why a folder that was chosen can't be shared, to say so.
  @State private var refusal: String?
  @State private var uploadFolders: [ServerHost.UploadFolder] = []
  /// Goes up when a folder for uploads is made, so they're listed again.
  @State private var uploadFoldersVersion = 0
  @State private var showingTransfers = false

  var body: some View {
    let files = self.host.configuration.files
    Form {
      Section {
        Toggle(isOn: self.sharing) {
          Text("Share files")
          Text("People can browse and download files from a folder on this Mac.")
        }
        if files.isOn {
          HostSharedFolderRow(host: self.host, choose: self.chooseFolder)
        }
      }

      if files.isOn {
        Section {
          Toggle(isOn: self.host.binding(\.files.allowsChanges)) {
            Text("Allow uploads and changes")
            Text("People whose accounts allow it can upload files, and make, rename, move or delete them. Deleted files go to the Trash.")
          }
        }

        if files.allowsChanges, self.host.sharedFolder != nil {
          Section {
            ForEach(self.uploadFolders) { folder in
              Label {
                Text(folder.name)
                Text(folder.isDropBox ? "Drop box" : "Upload folder")
              } icon: {
                Image(systemName: folder.isDropBox ? "tray.and.arrow.down.fill" : "folder.fill")
                  .foregroundStyle(folder.isDropBox ? AnyShapeStyle(.orange) : AnyShapeStyle(.blue))
              }
            }
            HStack {
              Spacer()
              Button("New Upload Folder") {
                self.makeUploadFolder(dropBox: false)
              }
              Button("New Drop Box") {
                self.makeUploadFolder(dropBox: true)
              }
            }
          } header: {
            Text("Upload folders and drop boxes")
          } footer: {
            HostFootnote("Any folder with “upload” in its name takes uploads. A folder with “drop box” in its name takes uploads, but only accounts that can view drop boxes see what's in it.")
          }
        }

        HostTransferLimitsSection(title: "Downloads", limits: self.host.binding(\.files.downloads), footnote: "Downloads beyond these wait their turn.")
        HostTransferLimitsSection(title: "Uploads", limits: self.host.binding(\.files.uploads), footnote: "Uploads beyond these are turned away, to try again shortly.")

        Section {
          LabeledContent {
            Button("Show…") {
              self.showingTransfers = true
            }
          } label: {
            Text("Transfers now")
            Text(self.transfersSummary)
          }
        }
      }
    }
    .formStyle(.grouped)
    .navigationTitle("Files")
    .task(id: "\(self.host.sharedFolder?.path(percentEncoded: false) ?? "") \(self.uploadFoldersVersion)") {
      self.uploadFolders = await self.host.uploadFolders()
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

  private func makeUploadFolder(dropBox: Bool) {
    Task {
      do {
        try await self.host.makeUploadFolder(dropBox: dropBox)
        self.uploadFoldersVersion += 1
      } catch {
        self.refusal = error.localizedDescription
      }
    }
  }
}

/// The folder that's shared: its icon, name and where it is, or that it can't be found, with ways
/// to show it, and to choose another. Before one's chosen, it says what it's for.
private struct HostSharedFolderRow: View {
  let host: ServerHost
  let choose: () -> Void

  /// The folder's own icon, looked up once, off the main thread, as a folder on a disk that's
  /// asleep can take a while to look at.
  @State private var icon: NSImage?

  var body: some View {
    LabeledContent {
      HStack {
        if let folder = self.host.sharedFolder {
          Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
          }
        }
        Button(self.host.sharedFolderName == nil ? "Choose Folder…" : "Change…", action: self.choose)
      }
    } label: {
      HStack(spacing: 8) {
        Image(nsImage: self.icon ?? Self.folderIcon)
          .resizable()
          .frame(width: 32, height: 32)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(self.host.sharedFolderName ?? "No folder chosen")
          if let folder = self.host.sharedFolder {
            Text(ServerHost.shownPath(of: folder.deletingLastPathComponent()))
              .font(.callout)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          } else if self.host.sharedFolderName == nil {
            Text("Only what's in the folder you choose is shared. Nothing else on your Mac is.")
              .font(.callout)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          } else if !self.host.isOpeningSharedFolder {
            Text("Can't be found")
              .font(.callout)
              .foregroundStyle(.orange)
          }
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

/// How many downloads or uploads go at once, and how fast, in all and for each person, each a
/// menu of sensible choices.
private struct HostTransferLimitsSection: View {
  let title: LocalizedStringKey
  @Binding var limits: HotlineServerConfiguration.TransferLimits
  let footnote: String

  var body: some View {
    Section {
      Picker("At once", selection: self.$limits.atOnce) {
        Self.counts(including: self.limits.atOnce)
      }
      Picker("At once per person", selection: self.$limits.atOncePerPerson) {
        Self.counts(including: self.limits.atOncePerPerson)
      }
      Picker("Speed limit", selection: self.$limits.bytesPerSecond) {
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
