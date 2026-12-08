#if os(macOS)
import SwiftUI

/// Your server, at the top of the Servers list while it's on, bigger than the servers under it: its
/// name and description, how many are on, and buttons to invite people, open its settings, and
/// connect. It isn't selected as a server in the list is. Double-clicking it
/// connects you as its admin, with a login that works once, from this Mac, so there's no password to
/// keep, and no bookmark to share by mistake.
struct HostServerRow: View {
  let host: ServerHost

  @Environment(\.openWindow) private var openWindow
  /// Whether the list's too narrow for its buttons beside its name, which then go under it
  @State private var isNarrow = false

  /// Narrower than this, the buttons go under its name and description, so they aren't cut short.
  private static let narrowWidth: CGFloat = 420
  /// How far in from the row's edges it is, on each side.
  private static let inset: CGFloat = 4
  private static let iconSize: CGFloat = 32
  /// Between its icon and its name, so its name starts where the names of the rows under it do.
  private static let iconSpacing: CGFloat = TrackerItemView.nameInset - Self.inset - Self.iconSize

  var body: some View {
    Group {
      if self.isNarrow {
        VStack(alignment: .leading, spacing: 6) {
          HStack(alignment: .top, spacing: Self.iconSpacing) {
            self.icon
            self.identity
            Spacer(minLength: 8)
            // Where the servers under it have theirs: 6 points in, as the card's padding is 4
            self.people
              .padding(.top, 2)
              .padding(.trailing, 2)
          }
          // A line of their own, under its name, so they never push its count out of line
          self.buttons
            .fixedSize()
            .padding(.leading, Self.iconSize + Self.iconSpacing)
        }
      } else {
        HStack(alignment: .center, spacing: Self.iconSpacing) {
          self.icon
          self.identity
          Spacer(minLength: 8)
          self.people
          self.buttons
            .fixedSize()
        }
      }
    }
    .padding(.vertical, 8)
    .padding(.horizontal, Self.inset)
    .contentShape(.rect)
    .onGeometryChange(for: Bool.self) { geometry in
      geometry.size.width < Self.narrowWidth
    } action: { isNarrow in
      self.isNarrow = isNarrow
    }
    .onTapGesture(count: 2) {
      Self.connectAsAdmin(self.host, with: self.openWindow)
    }
    .contextMenu {
      HostServerMenu(host: self.host)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Your server, \(self.host.configuration.name)")
  }

  private var icon: some View {
    ServerIcon(name: "Server Large", isSecure: self.host.takesSecureConnections)
      .frame(width: 28, height: 28)
      .accessibilityHidden(true)
  }

  /// Its name, and under it, what it's about
  private var identity: some View {
    let description = self.host.configuration.description.trimmingCharacters(in: .whitespacesAndNewlines)
    return VStack(alignment: .leading, spacing: 2) {
      Text(self.host.configuration.name)
        .font(.headline)
        .lineLimit(1)
        .truncationMode(.tail)
      Text(description.isEmpty ? "Your server" : description)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }
  }

  /// How many are on, as the list's other servers show it, no one included, as it's on
  private var people: some View {
    let count = self.host.people.count
    let said = switch count {
    case 0: "No one is on"
    case 1: "1 person is on"
    default: "\(count) people are on"
    }
    return HStack(spacing: 6) {
      Text(String(count))
        .foregroundStyle(.secondary)
      PulsingDot(color: .fileComplete)
        .frame(width: 7, height: 7)
    }
    .help(said)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(said)
  }

  /// Inviting people, its settings, and connecting, which is what it's mostly for
  private var buttons: some View {
    HStack(spacing: 6) {
      if let link = self.host.link, let url = URL(string: link) {
        let name = self.host.configuration.name
        ShareLink(item: url, subject: Text(name), message: Text("Join me on \(name), in Hotline.")) {
          Image(systemName: "square.and.arrow.up")
        }
        .buttonStyle(.bordered)
        .help("Send your link with Messages, Mail or AirDrop")
        .accessibilityLabel("Invite")
      }
      Button {
        Self.openSettings(of: self.host, with: self.openWindow)
      } label: {
        Image(systemName: "gearshape")
      }
      .buttonStyle(.bordered)
      .help("Server Settings")
      .accessibilityLabel("Server Settings")
      Button("Connect") {
        Self.connectAsAdmin(self.host, with: self.openWindow)
      }
      .buttonStyle(.borderedProminent)
      .help("Connect to your server as its admin")
    }
    .buttonBorderShape(.capsule)
    .controlSize(.small)
  }

  /// Whether it's in the list: while it's on, and, while the list's searched, when its name and
  /// description have every word searched for, as a tracker's servers' have to.
  static func isShown(for host: ServerHost, searching text: String) -> Bool {
    guard host.isRunning else {
      return false
    }
    let searchable = "\(host.configuration.name) \(host.configuration.description)".lowercased()
    return text.lowercased().split(separator: " ").allSatisfy { searchable.contains($0) }
  }

  /// Connects to it as its admin, or brings the window that is forward.
  static func connectAsAdmin(_ host: ServerHost, with openWindow: OpenWindowAction) {
    Task {
      if let server = await host.adminServer() {
        openWindow(id: "server", value: server)
      }
    }
  }

  /// Opens Settings, on your server.
  static func openSettings(of host: ServerHost, with openWindow: OpenWindowAction) {
    host.requestSettings()
    NSApp.activate()
    openWindow(id: "settings")
  }
}

/// What can be done with your server from the Servers list, when it's right-clicked
struct HostServerMenu: View {
  let host: ServerHost

  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Button {
      HostServerRow.connectAsAdmin(self.host, with: self.openWindow)
    } label: {
      Label("Connect as Admin", systemImage: "person.badge.key")
    }
    Button {
      if let server = self.host.guestServer() {
        self.openWindow(id: "server", value: server)
      }
    } label: {
      Label("Connect as Guest", systemImage: "person")
    }

    Divider()

    Button {
      if let link = self.host.link {
        ServerHost.copy(link)
      }
    } label: {
      Label("Copy Link", systemImage: "link")
    }
    .disabled(self.host.link == nil)

    Divider()

    Button {
      HostServerRow.openSettings(of: self.host, with: self.openWindow)
    } label: {
      Label("Server Settings…", systemImage: "gearshape")
    }
  }
}
#endif
