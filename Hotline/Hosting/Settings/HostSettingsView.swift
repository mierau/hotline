#if os(macOS)
import SwiftUI

/// Settings ▸ Server: the server this Mac hosts. At the top is the server itself, as people see it,
/// with one big button to turn it on or off, and while it's on, how many are here and the link to
/// bring more. Who they are is in the Activity window. The first time, before it's ever been on,
/// that's a welcome instead. Under it are the parts of setting it up, a row each, saying how
/// they're set, which open as pages of their own, as System Settings' do. They're there whether
/// it's on or off, so anything can be set up first. Last are this Mac's own switches for it:
/// opening at login, staying awake, and the menu bar.
struct HostSettingsView: View {
  /// Your server, or another, as a test has it.
  let host: ServerHost

  @State private var path: [HostSettingsPage]

  /// Opens on your server, or another, or on one of its pages, as a test has it.
  init(host: ServerHost? = nil, page: HostSettingsPage? = nil) {
    self.host = host ?? .shared
    self._path = State(initialValue: page.map { [$0] } ?? [])
  }

  var body: some View {
    NavigationStack(path: self.$path) {
      HostSettingsHome(host: self.host)
        .navigationDestination(for: HostSettingsPage.self) { page in
          switch page {
          case .audience:
            HostAudiencePage(host: self.host)
          case .appearance:
            HostAppearancePage(host: self.host)
          case .files:
            HostFilesPage(host: self.host)
          case .board:
            HostBoardPage(host: self.host)
          case .news:
            HostNewsPage(host: self.host)
          case .advanced:
            HostAdvancedPage(host: self.host)
          }
        }
    }
    // Every switch centered on its row, its sheets' too.
    .toggleStyle(HostSwitchStyle())
    // A page something asked for, as putting a problem right does.
    .onChange(of: self.host.settingsPageRequest, initial: true) { _, page in
      if let page {
        self.path = [page]
        self.host.settingsPageRequest = nil
      }
    }
  }
}

/// Your server, then a row for each part of setting it up, then how it fits in on this Mac.
private struct HostSettingsHome: View {
  let host: ServerHost

  @State private var managingAccounts = false

  var body: some View {
    Form {
      HostHeroSection(host: self.host)

      Section {
        // With the icon of who's chosen, as Audience shows it.
        let reach = self.host.configuration.hostReach
        NavigationLink(value: HostSettingsPage.audience) {
          HostSetupRow(symbol: reach.symbol, symbolScale: reach.symbolScale, color: reach.color, title: "Audience", summary: self.audienceSummary, warns: self.internetProblem != nil)
        }
        // In every color, as it's how your server looks, so it never matches the row above it.
        NavigationLink(value: HostSettingsPage.appearance) {
          HostSetupRow(symbol: "photo.fill", fill: self.colorful, title: "Appearance", summary: self.appearanceSummary)
        }
        NavigationLink(value: HostSettingsPage.files) {
          HostSetupRow(symbol: "folder.fill", color: .blue, title: "Files", summary: self.host.filesSummary, warns: self.host.filesProblem != nil)
        }
        // Yellow, as Hotline's own icon for the board is a note pinned up, and the pin's how its
        // window posts to it.
        NavigationLink(value: HostSettingsPage.board) {
          HostSetupRow(symbol: "pin.fill", color: .yellow, title: "Message Board", summary: self.host.boardSummary)
        }
        // In a color of its own, as Audience's can be orange, blue or green.
        NavigationLink(value: HostSettingsPage.news) {
          HostSetupRow(symbol: "newspaper.fill", color: .purple, title: "News", summary: self.host.newsSummary)
        }
        // The same accounts window as for other servers, so a sheet, not a page. In Hotline's red,
        // as admins' names are.
        Button {
          self.managingAccounts = true
        } label: {
          HostSetupRow(symbol: "person.crop.circle.fill", color: .hotlineRed, title: "Accounts", summary: self.accountsSummary, showsChevron: true)
        }
        .buttonStyle(.plain)
        NavigationLink(value: HostSettingsPage.advanced) {
          HostSetupRow(symbol: "gearshape.fill", color: .gray, title: "Advanced", summary: "Backup, ports, classic users and activity")
        }
      }

      // This Mac's preferences, not the server's, so they aren't in its folder or its export.
      // Opening at login is Hotline's own, in General too, and here as it's what brings the server
      // back after a restart.
      Section {
        OpenAtLoginToggle("Open Hotline at login")
        Toggle("Keep this Mac awake while it's on", isOn: Binding {
          self.host.keepsMacAwake
        } set: { keeps in
          self.host.keepMacAwake(keeps)
        })
        Toggle("Show in menu bar", isOn: Binding {
          self.host.showsMenuBarItem
        } set: { shows in
          self.host.showMenuBarItem(shows)
        })
      } footer: {
        HostFootnote("Your server will come back online automatically when Hotline opens, if it was running when Hotline quit.")
      }
    }
    .formStyle(.grouped)
    .task(id: self.host.accountsVersion) {
      await self.host.countAccounts()
    }
    .task(id: self.host.activityVersion) {
      await self.host.countNews()
    }
    .sheet(isPresented: self.$managingAccounts) {
      AccountManagerView()
        .environment(\.accountManager, self.host)
        .id(self.host.accountsVersion)
        .frame(width: 400, height: 450)
        .presentationSizing(.fitted)
    }
  }

  /// Why people outside can't get in, when they're wanted but the router didn't let them.
  private var internetProblem: String? {
    guard self.host.configuration.hostReach != .network, case .failed(let failure, _) = self.host.internet.status else {
      return nil
    }
    return HostInternetText.summary(of: failure)
  }

  private var audienceSummary: String {
    if let problem = self.internetProblem {
      return problem
    }
    return self.host.configuration.hostReach.name
  }

  /// What people see of it beyond its name: how many banners, and whether there's an agreement, as
  /// Accounts says how many accounts there are, and whether guests can come in.
  private var appearanceSummary: String {
    let configuration = self.host.configuration
    // A banner's only shown while there's one to show.
    let banners = if !configuration.showsBanner || configuration.banners.isEmpty {
      "No banner"
    } else if configuration.banners.count == 1 {
      "1 banner"
    } else {
      "\(configuration.banners.count) banners"
    }
    return banners + ", " + (configuration.showsAgreement ? "agreement enabled" : "agreement disabled")
  }

  /// Appearance's icon, from sunshine to sky.
  private var colorful: AnyShapeStyle {
    AnyShapeStyle(LinearGradient(colors: [.yellow, .orange, .pink, .purple, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
  }

  /// How many accounts there are, once they've been counted, and whether guests can come in.
  private var accountsSummary: String {
    let guests = self.host.configuration.allowsGuests ? "guests enabled" : "guests disabled"
    guard let count = self.host.accountCount else {
      return HostActivityText.capitalized(guests)
    }
    let accounts = switch count {
    case 0: "No accounts"
    case 1: "1 account"
    default: "\(count) accounts"
    }
    return accounts + ", " + guests
  }
}

// MARK: - Your Server

/// The server itself, at the top: as people see it, with the button to turn it on or off, and while
/// it's on, how many are here, and the link to bring more. A welcome, before it's ever been on.
private struct HostHeroSection: View {
  let host: ServerHost

  var body: some View {
    Section {
      if !self.host.hasStarted, self.host.state == .stopped {
        HostWelcome(host: self.host)
      } else {
        HostServerCard(host: self.host)
      }
      // What went wrong, in a row of its own, as the card above is busy enough.
      if let problem = self.problem {
        HostProblemRow(host: self.host, problem: problem)
      }
      if self.host.isRunning, let link = self.host.link {
        HostInviteRow(host: self.host, link: link)
      }
    }
  }

  /// What went wrong, why it isn't taking secure connections while it's on, when it should, and
  /// why it can't share files, when it should.
  private var problem: HostProblem? {
    self.host.problem ?? (self.host.isRunning ? self.host.secureProblem.map { HostProblem($0) } : nil) ?? self.host.filesProblem
  }
}

/// The first time: what a server's for, a name for it, and the way to turn it on.
private struct HostWelcome: View {
  let host: ServerHost

  /// The name as it's typed, which is only set once it's done, or the server's turned on.
  @State private var name = ""
  @FocusState private var naming: Bool

  var body: some View {
    VStack(spacing: 14) {
      HostHeroBanner(host: self.host, isOn: true)
      VStack(spacing: 4) {
        HostServerTitle(host: self.host, title: "Hotline Server")
        // Smaller than the title, as System Settings has a pane's few words about itself, and
        // narrower than the card, so it isn't up against its edges.
        Text("Create your own free, independent community on your network at home or work, or on the internet.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: 280)
      }
      // A little more room between what it is and what you do than between what you do.
      .padding(.bottom, 4)
      TextField("Name", text: self.$name, prompt: Text("Name your server"))
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
        .multilineTextAlignment(.center)
        .frame(width: 220)
        .focused(self.$naming)
        .onSubmit(self.setName)
        .onChange(of: self.naming) { _, naming in
          if !naming {
            self.setName()
          }
        }
        // No longer than every place it goes shows whole.
        .onChange(of: self.name) { _, typed in
          let kept = HotlineServerConfiguration.fittingName(typed)
          if kept != typed {
            self.name = kept
          }
        }
        .onAppear {
          self.name = self.host.configuration.name
        }
        .onDisappear(perform: self.setName)
      HostPowerButton(host: self.host, willStart: self.setName)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 8)
  }

  /// Sets the name as it's typed, unless it's been emptied.
  private func setName() {
    let name = HotlineServerConfiguration.cleanedName(self.name)
    if !name.isEmpty, name != self.host.configuration.name {
      self.host.update { $0.name = name }
    }
  }
}

/// Your server, as people see it, on or off, with the button to turn it on or off, and how it's
/// doing: how many are here, with who they are in the Activity window.
private struct HostServerCard: View {
  let host: ServerHost

  var body: some View {
    let isOn = self.host.state != .stopped
    VStack(spacing: 14) {
      HostHeroBanner(host: self.host, isOn: isOn)
      // Its name alone, as its description is on the Appearance page, and how it's doing under
      // it, as the welcome has what it's for, before the button that changes it.
      VStack(spacing: 4) {
        HostServerTitle(host: self.host, title: self.host.configuration.name)
        HostStatusLine(host: self.host)
      }
      .padding(.bottom, 4)
      // Turning it on, big and alone, as the welcome has it. While it's on, turning it off, with
      // who's come beside it, as big. Looking back while it's off is on the Advanced page, and in
      // the menu bar.
      if self.host.state == .running || self.host.state == .stopping {
        HStack(spacing: 12) {
          HostPowerButton(host: self.host, labelWidth: 110)
          HostActivityButton(host: self.host, size: .extraLarge, labelWidth: 110)
        }
      } else {
        HostPowerButton(host: self.host)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 8)
  }
}

/// The server's banner, when it shows one, in color while it's on and gray while it's off.
private struct HostHeroBanner: View {
  let host: ServerHost
  let isOn: Bool

  var body: some View {
    let configuration = self.host.configuration
    if configuration.showsBanner, let banner = configuration.banners.first {
      HostBannerPreview(url: self.host.bannerURL(banner))
        .aspectRatio(468.0 / 60.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .saturation(self.isOn ? 1 : 0.1)
        .opacity(self.isOn ? 1 : 0.8)
        .accessibilityLabel("Banner")
    }
  }
}

/// The server's name after Hotline's globe, as the server's window shows it to people who connect,
/// with the lock while it takes secure connections. It's in color whether it's on or off, as the
/// dot under it says which.
private struct HostServerTitle: View {
  let host: ServerHost
  let title: String

  var body: some View {
    HStack(spacing: 8) {
      ServerIcon(name: "Server Large", isSecure: self.host.takesSecureConnections)
        .frame(width: 28, height: 28)
      Text(self.title)
        .font(.title2.weight(.semibold))
    }
  }
}

/// Turning it on, in blue, and off again, in the same place, in gray, both big and glass. Turning
/// it off asks first when anyone's on.
private struct HostPowerButton: View {
  let host: ServerHost
  /// What to do first, before it's turned on, like setting a name that's still being typed.
  var willStart: (() -> Void)?
  /// How wide its title's room is at least: wide alone, and narrower beside another button.
  var labelWidth: CGFloat = 160

  @Environment(\.hostDrawsGlass) private var drawsGlass
  @State private var confirmingStop = false
  /// What everyone on is told as it stops, as the host writes it.
  @State private var stopMessage = HotlineServer.defaultStopMessage

  var body: some View {
    let isOn = self.host.state == .running || self.host.state == .stopping
    Button {
      if isOn {
        self.turnOff()
      } else {
        self.willStart?()
        Task { await self.host.start() }
      }
    } label: {
      Text(self.title)
        .frame(minWidth: self.labelWidth)
    }
    // Blue to turn it on, and red to turn it off, as that ends everyone's visit.
    .modifier(HostGlassButtonStyle(prominent: true, glass: self.drawsGlass))
    .tint(isOn ? Color.red : nil)
    .controlSize(.extraLarge)
    .disabled(self.host.state == .starting || self.host.state == .stopping)
    // What to tell everyone on, as they're disconnected.
    .alert("Stop your server?", isPresented: self.$confirmingStop) {
      TextField("Message to everyone", text: self.$stopMessage)
      Button("Stop Server", role: .destructive) {
        let message = self.stopMessage
        Task { await self.host.stop(message: message) }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("^[\(self.host.people.count) person](inflect: true) will be disconnected and shown this message.")
    }
  }

  private var title: String {
    switch self.host.state {
    case .stopped:
      "Start Server"
    case .starting:
      "Starting…"
    case .running:
      // With more to come when there are people to tell.
      self.host.people.isEmpty ? "Stop Server" : "Stop Server…"
    case .stopping:
      "Stopping…"
    }
  }

  private func turnOff() {
    if self.host.people.isEmpty {
      Task { await self.host.stop() }
    } else {
      self.stopMessage = HotlineServer.defaultStopMessage
      self.confirmingStop = true
    }
  }
}

/// Glass, prominent for turning it on, or in pictures taken offscreen, which can't draw glass,
/// capsules in the same colors.
private struct HostGlassButtonStyle: ViewModifier {
  let prominent: Bool
  let glass: Bool

  func body(content: Content) -> some View {
    switch (self.glass, self.prominent) {
    case (true, true):
      content.buttonStyle(.glassProminent)
    case (true, false):
      content.buttonStyle(.glass)
    case (false, true):
      content.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
    case (false, false):
      content.buttonStyle(.bordered).buttonBorderShape(.capsule)
    }
  }
}

/// The way to the Activity window, showing everyone: a glass capsule, small beside other things,
/// or as big as the button it's beside.
struct HostActivityButton: View {
  let host: ServerHost
  var title: LocalizedStringKey = "Activity"
  var size: ControlSize = .small
  /// How wide its title's room is at least, to match the button beside it.
  var labelWidth: CGFloat? = nil

  @Environment(\.openWindow) private var openWindow
  @Environment(\.hostDrawsGlass) private var drawsGlass

  var body: some View {
    Button {
      self.host.requestActivity(of: nil)
      self.openWindow(id: HostActivityWindow.id)
    } label: {
      Text(self.title)
        .frame(minWidth: self.labelWidth)
    }
    .modifier(HostGlassButtonStyle(prominent: false, glass: self.drawsGlass))
    .controlSize(self.size)
  }
}

/// How it's doing, under its name, after a dot: green while it's on, with how long it's been on
/// until people come, then how many have, and gray while it's off, as the sidebar's dot is.
/// Anything wrong is in a row of its own under the card. While it's turning on or off, as its
/// button says, it's as it was until it's done, so the buttons under it don't move as one's
/// clicked.
private struct HostStatusLine: View {
  let host: ServerHost

  var body: some View {
    HStack(spacing: 6) {
      switch self.host.state {
      case .running, .stopping:
        Circle()
          .fill(.green)
          .frame(width: 7, height: 7)
        if let connected = self.connected {
          Text(connected)
        } else if let started = self.host.startedAt {
          // Each minute counted from when it started, so a minute on is said as soon as it's
          // been one.
          TimelineView(.periodic(from: started, by: 60)) { context in
            Text(HostActivityText.uptime(since: started, at: context.date).map { "Hotline server online for \($0)" } ?? "Hotline server is online")
          }
        } else {
          Text("Hotline server is online")
        }
      case .stopped, .starting:
        Circle()
          .fill(.tertiary)
          .frame(width: 7, height: 7)
        Text("Hotline server is offline")
      }
    }
    .font(.callout)
    .foregroundStyle(.secondary)
  }

  /// How many are connected, as "3 people connected", or nil while nobody is.
  private var connected: String? {
    switch self.host.people.count {
    case 0:
      nil
    case 1:
      "1 person connected"
    case let count:
      "\(count) people connected"
    }
  }
}

/// Something that went wrong, to put right, in a row of its own under the server: what, in orange
/// on the left, and the way to put it right on the right, when Hotline has one.
private struct HostProblemRow: View {
  let host: ServerHost
  let problem: HostProblem

  @Environment(\.hostDrawsGlass) private var drawsGlass

  var body: some View {
    HostControlRow {
      Label {
        Text(self.problem.text)
          .fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(systemName: "exclamationmark.triangle.fill")
      }
      .font(.subheadline)
      .foregroundStyle(.orange)
    } controls: {
      // Named for what it does, as "Fix" would sound like it's put right by itself.
      if let fix = self.problem.fix {
        Button(Self.title(of: fix)) {
          self.perform(fix)
        }
        .modifier(HostGlassButtonStyle(prominent: false, glass: self.drawsGlass))
        .controlSize(.small)
        // Not while an update's being checked for, or installed, as Check for Updates isn't.
        .disabled(fix == .update && !AppUpdate.shared.canCheck)
      }
    }
  }

  private static func title(of fix: HostProblem.Fix) -> LocalizedStringKey {
    switch fix {
    case .ports:
      "Choose Ports…"
    case .update:
      "Check for Updates…"
    case .sharedFolder:
      "Choose Folder…"
    }
  }

  private func perform(_ fix: HostProblem.Fix) {
    switch fix {
    case .ports:
      // Where the ports are, near its top.
      self.host.settingsPageRequest = .advanced
    case .update:
      AppUpdate.shared.checkForUpdates()
    case .sharedFolder:
      self.host.settingsPageRequest = .files
    }
  }
}

/// The link people connect with, on the left, which copies it as it's clicked, and on the right,
/// sharing it, and going in yourself, as the server's admin.
private struct HostInviteRow: View {
  let host: ServerHost
  let link: String

  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      // The whole address and the whole buttons: on one line when they fit, or else the buttons
      // under the address, still at the right. Only an address too long for a line of its own is
      // shortened, in the middle.
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) {
          self.linkButton
          Spacer(minLength: 8)
          self.buttons
        }
        VStack(alignment: .leading, spacing: 8) {
          self.linkButton
          HStack(spacing: 8) {
            Spacer(minLength: 0)
            self.buttons
          }
        }
      }
      .buttonBorderShape(.capsule)
      if let note = self.note {
        Text(note)
          .font(.callout)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var linkButton: some View {
    HostLinkButton(link: self.link, others: self.otherLinks)
  }

  /// Sharing the link and connecting, which are never squeezed.
  private var buttons: some View {
    HStack(spacing: 8) {
      if let url = URL(string: self.link) {
        let name = self.host.configuration.name
        ShareLink(item: url, subject: Text(name), message: Text("Join me on \(name), in Hotline.")) {
          Image(systemName: "square.and.arrow.up")
        }
        .help("Share your link with Messages, Mail or AirDrop")
        .accessibilityLabel("Share Link")
      }
      Button("Connect") {
        HostServerRow.connectAsAdmin(self.host, with: self.openWindow)
      }
      .help("Connect to your server as its admin")
    }
    .fixedSize()
  }

  /// The other links there are, for the link's menu: the one for this network, while the link's
  /// for anywhere, and the one older apps open.
  private var otherLinks: [(title: String, link: String)] {
    var links: [(title: String, link: String)] = []
    if self.host.linksFromAnywhere, let local = self.host.localLink {
      links.append(("Copy Link for This Network", local))
    }
    if let older = self.host.linkForOlderApps {
      links.append(("Copy Link for Classic Hotline", older))
    }
    return links
  }

  /// Said when people anywhere are wanted, but the router hasn't let them in, so the link's only
  /// for this network.
  private var note: String? {
    guard self.host.configuration.internet.isOn, case .failed = self.host.internet.status else {
      return nil
    }
    return "For now, this link only works on your network."
  }
}

/// The link people connect with, shown as its address, without hotlines://, as Safari shows
/// addresses, which copies the whole link when it's clicked, as the icon beside it says, and says
/// so with a checkmark. The other links it has are in its menu.
private struct HostLinkButton: View {
  let link: String
  let others: [(title: String, link: String)]

  /// When it was last copied, which the checkmark is shown for a moment from.
  @State private var copiedAt: Date?

  var body: some View {
    Button(action: self.copy) {
      HStack(spacing: 6) {
        Text(self.address)
          .lineLimit(1)
          .truncationMode(.middle)
        HostCopyIcon(copied: self.copiedAt != nil, resting: .tertiary)
          .imageScale(.small)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Copy Link")
    .accessibilityLabel("Copy link, \(self.link)")
    .contextMenu {
      Button("Copy Link", action: self.copy)
      ForEach(self.others, id: \.title) { other in
        Button(other.title) {
          ServerHost.copy(other.link)
        }
      }
    }
    .modifier(HostCopiedMoment(copiedAt: self.$copiedAt))
  }

  /// The link without its scheme: the address, and port when it's not the usual one.
  private var address: String {
    guard let range = self.link.range(of: "://") else {
      return self.link
    }
    return String(self.link[range.upperBound...])
  }

  private func copy() {
    ServerHost.copy(self.link)
    AccessibilityNotification.Announcement("Link copied").post()
    withAnimation {
      self.copiedAt = .now
    }
  }
}

// MARK: - Setting It Up

/// A part of setting it up, as System Settings lists them: its icon, how it's set, and the way in.
private struct HostSetupRow: View {
  let symbol: String
  /// How big its symbol's drawn, for one that's wider or rounder than most.
  var symbolScale: CGFloat = 1
  /// What its icon's square is filled with: a color, as most are, or more than one.
  let fill: AnyShapeStyle
  let title: String
  let summary: String
  /// Whether how it's set is a problem, to put right.
  var warns = false
  /// Whether it draws its own chevron, as one that opens a sheet does, where a page's link draws it.
  var showsChevron = false

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: self.symbol)
        .font(.system(size: 13 * self.symbolScale, weight: .semibold))
        .foregroundStyle(.white)
        .frame(width: 26, height: 26)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(self.fill))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(self.title)
        Text(self.summary)
          .font(.callout)
          .foregroundStyle(self.warns ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
          // A problem's said in full, over two lines if it needs them.
          .lineLimit(self.warns ? 2 : 1)
          .fixedSize(horizontal: false, vertical: self.warns)
      }
      Spacer(minLength: 0)
      // Beside the way in, as System Settings marks something to put right.
      if self.warns {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
          .accessibilityLabel("Warning")
      }
      if self.showsChevron {
        Image(systemName: "chevron.right")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
    }
    .padding(.vertical, 2)
    .contentShape(.rect)
  }
}

extension HostSetupRow {
  /// One whose icon's in a color, shaded as System Settings' are.
  init(symbol: String, symbolScale: CGFloat = 1, color: Color, title: String, summary: String, warns: Bool = false, showsChevron: Bool = false) {
    self.init(symbol: symbol, symbolScale: symbolScale, fill: AnyShapeStyle(color.gradient), title: title, summary: summary, warns: warns, showsChevron: showsChevron)
  }
}

// MARK: - Pieces

/// Someone connected, as the server's host sees them: who they are, where from, and how long.
struct HostPersonRow: View {
  let person: HotlineServerPerson

  var body: some View {
    HStack(spacing: 8) {
      Image("Classic/\(self.person.iconID)")
        .interpolation(.none)
        .frame(width: 16, height: 16)
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 4) {
          Text(self.person.name)
            .foregroundStyle(self.person.isAdmin ? Color.hotlineRed : Color.primary)
          if self.person.isIdle {
            Text("Idle")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        Text("\(self.person.login ?? "guest") · \(self.person.address)")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer()
      if self.person.isEncrypted {
        Image(systemName: "lock.fill")
          .font(.caption)
          .foregroundStyle(.secondary)
          .help("Connected securely")
      }
      TimelineView(.everyMinute) { context in
        Text(Self.time(since: self.person.connectedAt, now: context.date))
          .font(.caption)
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
    }
  }

  /// How long someone's been on, in its largest unit, as "3 min" or "2 hr".
  static func time(since start: Date, now: Date) -> String {
    let seconds = max(60, now.timeIntervalSince(start))
    return Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 1, fractionalPart: .hide(rounded: .down)))
  }
}

/// A row with a title and a line under it, and its controls at its end, centered on it, as a form
/// would put them by its title, high beside the line under it.
struct HostControlRow<Label: View, Controls: View>: View {
  @ViewBuilder let label: () -> Label
  @ViewBuilder let controls: () -> Controls

  var body: some View {
    HStack(spacing: 10) {
      LabeledContent {
        EmptyView()
      } label: {
        self.label()
      }
      self.controls()
        .fixedSize()
    }
  }
}

/// A switch at a row's end, centered on it, as a form would put it by its title, high beside a line
/// under it. Its label's still a form's, with a title and a gray line, and says what the switch is
/// to VoiceOver from the switch itself. A label that can't be changed is dimmed with its switch.
struct HostSwitchStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    HostCenteredSwitch(configuration: configuration)
  }
}

private struct HostCenteredSwitch: View {
  let configuration: ToggleStyleConfiguration

  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    HStack(spacing: 10) {
      LabeledContent {
        EmptyView()
      } label: {
        self.configuration.label
      }
      .opacity(self.isEnabled ? 1 : 0.5)
      .accessibilityHidden(true)
      Toggle(isOn: self.configuration.$isOn) {
        self.configuration.label
      }
      .toggleStyle(.switch)
      .labelsHidden()
    }
  }
}

/// A row with more behind it, as the main page's rows have: a chevron at its end says so, and a
/// click anywhere on it opens it. What's beside the chevron, like a copy button, still does what it
/// does. The chevron's the button VoiceOver finds.
struct HostDisclosureRow<Label: View, Accessory: View>: View {
  /// What opening it shows, as the chevron's tooltip says.
  let help: String
  let open: () -> Void
  @ViewBuilder let label: () -> Label
  @ViewBuilder let accessory: () -> Accessory

  var body: some View {
    // The chevron beside the labeled part, rather than in it, so it's centered on the row, as a
    // labeled row would put it by the title's line, high beside a summary under it.
    HStack(spacing: 10) {
      LabeledContent {
        EmptyView()
      } label: {
        self.label()
      }
      // Beside the chevron, centered with it.
      self.accessory()
      Button(action: self.open) {
        Image(systemName: "chevron.right")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .buttonStyle(.borderless)
      .help(self.help)
      .accessibilityLabel(self.help)
    }
    .contentShape(.rect)
    .onTapGesture(perform: self.open)
  }
}

extension HostDisclosureRow where Accessory == EmptyView {
  /// One with nothing beside its chevron.
  init(help: String, open: @escaping () -> Void, @ViewBuilder label: @escaping () -> Label) {
    self.init(help: help, open: open, label: label, accessory: { EmptyView() })
  }
}

/// Copies `text`, as its icon says, at a row's trailing edge, and says so with a checkmark for a
/// moment, as the link does.
struct HostCopyButton: View {
  let text: String
  /// What it copies, as its tooltip says.
  let help: String

  /// When it was last copied, which the checkmark is shown for a moment from.
  @State private var copiedAt: Date?

  var body: some View {
    Button {
      ServerHost.copy(self.text)
      AccessibilityNotification.Announcement("Copied").post()
      withAnimation {
        self.copiedAt = .now
      }
    } label: {
      HostCopyIcon(copied: self.copiedAt != nil)
    }
    .buttonStyle(.borderless)
    .help(self.help)
    .accessibilityLabel(self.help)
    .modifier(HostCopiedMoment(copiedAt: self.$copiedAt))
  }
}

/// The copy icon, which is a green checkmark while something's just been copied, and otherwise in
/// `resting`, the color of whatever it's on, unless that's said.
private struct HostCopyIcon: View {
  let copied: Bool
  var resting: HierarchicalShapeStyle = .primary

  var body: some View {
    Image(systemName: self.copied ? "checkmark" : "doc.on.doc")
      .foregroundStyle(self.copied ? AnyShapeStyle(.green) : AnyShapeStyle(self.resting))
      .contentTransition(.symbolEffect(.replace))
  }
}

/// Clears when something was copied a moment after it was, which its checkmark is shown for.
/// Each copy starts the moment again, as it cancels the one before.
private struct HostCopiedMoment: ViewModifier {
  @Binding var copiedAt: Date?

  func body(content: Content) -> some View {
    content.task(id: self.copiedAt) {
      guard self.copiedAt != nil else {
        return
      }
      do {
        try await Task.sleep(for: .seconds(1.5))
      } catch {
        return
      }
      withAnimation {
        self.copiedAt = nil
      }
    }
  }
}

/// The server's icon, in the style of Settings' others: green while it's on.
struct HostIcon: View {
  /// What's on it, and what the menu bar shows: broadcasting, until the server has an icon of its
  /// own. Not Wi-Fi, which the menu bar has already, and Audience has for your network.
  static let symbol = "dot.radiowaves.left.and.right"

  var size: CGFloat = 22
  var isOn = true

  var body: some View {
    RoundedRectangle(cornerRadius: self.size * 0.225, style: .continuous)
      .fill(LinearGradient(
        colors: self.isOn ? [Color(red: 0.36, green: 0.82, blue: 0.42), Color(red: 0.18, green: 0.64, blue: 0.29)] : [Color(white: 0.68), Color(white: 0.52)],
        startPoint: .top, endPoint: .bottom
      ))
      .overlay {
        Image(systemName: Self.symbol)
          .font(.system(size: self.size * 0.5, weight: .semibold))
          .foregroundStyle(.white)
      }
      .frame(width: self.size, height: self.size)
      .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
  }
}

/// The server's entry in Settings' sidebar, with a dot saying whether it's on, whichever pane is
/// open: green, and pulsing as the Servers window's do, while it is, and gray while it isn't.
struct HostSettingsLabel: View {
  var host: ServerHost = .shared

  var body: some View {
    Label {
      HStack {
        Text("Server")
        Spacer()
        Group {
          if self.host.isRunning {
            PulsingDot(color: .fileComplete)
          } else {
            Circle()
              .fill(.tertiary)
          }
        }
        .frame(width: 7, height: 7)
        .padding(.trailing, 2)
        .accessibilityElement()
        .accessibilityLabel(self.host.isRunning ? "Online" : "Offline")
      }
    } icon: {
      // Hotline's globe, as your server shows in people's Servers lists, where the panes above have
      // squares, as Identity has the icon people see you with.
      Image("Server Large")
        .resizable()
        .scaledToFit()
        .frame(width: 22, height: 22)
        .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
    }
  }
}

extension EnvironmentValues {
  /// Whether your server's big button is Liquid Glass, as it is everywhere but in pictures of
  /// Settings taken offscreen, which can't draw glass, and so turn it off.
  @Entry var hostDrawsGlass = true
}

extension ServerHost {
  /// A binding to part of the configuration, which saves it as it's changed.
  func binding<Value>(_ keyPath: WritableKeyPath<HotlineServerConfiguration, Value>) -> Binding<Value> {
    Binding {
      self.configuration[keyPath: keyPath]
    } set: { value in
      self.update { $0[keyPath: keyPath] = value }
    }
  }
}

extension HotlineServerConfiguration {
  /// Whether classic Hotline apps, and others without secure connections, can connect.
  var allowsOlderApps: Bool {
    get { !self.encryption.isRequired }
    set { self.encryption.isRequired = !newValue }
  }
}

extension View {
  /// Asks how long to ban someone for, and why, as Hotline asks: 30 minutes, only while it's on, as
  /// a ban that short is kept in memory; a day or a week; or forever.
  func hostBanSheet(name: String?, isPresented: Binding<Bool>, offersThirtyMinutes: Bool = true, explanation: String = "They’ll be disconnected, and no one at their address can connect until the ban ends.", ban: @escaping (_ length: Duration?, _ reason: String) -> Void) -> some View {
    self.sheet(isPresented: isPresented) {
      BanSheet(
        name: name,
        lengths: BanLength.offered(takingLengths: true).filter { $0 != .thirtyMinutes || offersThirtyMinutes },
        asksWhy: true,
        explanation: explanation
      ) { length, reason in
        ban(length.duration, reason)
      }
    }
  }
}
#endif
