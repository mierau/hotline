import ServiceManagement
import SwiftUI

struct GeneralSettingsView: View {
  var body: some View {
    @Bindable var preferences = Prefs.shared

    Form {
      Section {
        OpenAtLoginToggle()
        Toggle("Show recent servers", isOn: $preferences.showRecentServers)
        // Themes are only on macOS 27 and later.
        if #available(macOS 27, *) {
          Toggle("Use server themed colors", isOn: $preferences.useServerThemedColors)
        }
      }

      // The reply shown whether it's on or not, to write ahead of time and turn on later. Refusing
      // private messages is in Privacy, with who else can reach you.
      Section {
        Toggle("Automatically reply to private messages", isOn: $preferences.enableAutomaticMessage)
        // In Markdown, as it's sent, across the row, from the left, as what you write is, and not
        // at the right, as a form puts what goes with a label.
        DeferredMarkdownField(text: $preferences.automaticMessage, prompt: "Write a reply")
      }

      Section("Downloads") {
        HStack(spacing: 4) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Download files to:")
            HStack(spacing: 4) {
              Image(nsImage: NSWorkspace.shared.icon(forFile: preferences.resolvedDownloadFolder.resolvingSymlinksInPath().path))
                .resizable()
                .frame(width: 16, height: 16)
              Text(preferences.downloadFolderDisplay ?? "Downloads")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
          }

          Spacer()

          Button("Change…") {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.message = "Choose a location for your downloads"
            if panel.runModal() == .OK, let url = panel.url {
              if url.standardizedFileURL == URL.downloadsDirectory.standardizedFileURL {
                preferences.downloadFolderBookmark = nil
              } else if let bookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                preferences.downloadFolderBookmark = bookmark
              }
            }
          }
          .buttonBorderShape(.capsule)
          .controlSize(.small)
          if preferences.downloadFolderDisplay != nil {
            Button("Reset") {
              preferences.downloadFolderBookmark = nil
            }
            .buttonBorderShape(.capsule)
            .controlSize(.small)
          }
        }
      }

    }
    .formStyle(.grouped)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }
}

/// Opening Hotline at login, as macOS keeps it, in System Settings ▸ General ▸ Login Items, where
/// it can be changed too, and where macOS may want it allowed first. A server that was on when
/// Hotline quit comes back on with it, so Settings ▸ Server has this too, beside the server's own
/// settings for this Mac. Each reads macOS's answer as it appears, so the two always agree.
struct OpenAtLoginToggle: View {
  private let title: LocalizedStringKey
  @State private var status = SMAppService.mainApp.status
  @State private var problem: String?

  /// "Open at login" in General, or named for where else it is.
  init(_ title: LocalizedStringKey = "Open at login") {
    self.title = title
  }

  var body: some View {
    Toggle(isOn: Binding {
      self.status == .enabled || self.status == .requiresApproval
    } set: { opens in
      self.open(atLogin: opens)
    }) {
      Text(self.title)
      if let problem = self.problem {
        Text(problem)
      }
    }
    .onAppear(perform: self.refresh)
    // Login Items can be changed in System Settings while Hotline's open.
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      self.refresh()
    }
    if self.status == .requiresApproval {
      LabeledContent {
        Button("Open Login Items…") {
          SMAppService.openSystemSettingsLoginItems()
        }
      } label: {
        Text("macOS is waiting for you to allow it.")
      }
    }
  }

  private func open(atLogin opens: Bool) {
    let service = SMAppService.mainApp
    self.problem = nil
    do {
      if opens, service.status != .enabled {
        try service.register()
      } else if !opens, service.status != .notRegistered {
        try service.unregister()
      }
    } catch {
      // Waiting to be allowed isn't a failure: the row under it says so.
      if service.status != .requiresApproval {
        self.problem = error.localizedDescription
      }
    }
    self.refresh()
  }

  private func refresh() {
    self.status = SMAppService.mainApp.status
  }
}

#Preview {
  GeneralSettingsView()
    .frame(width: 570, height: 500)
}
