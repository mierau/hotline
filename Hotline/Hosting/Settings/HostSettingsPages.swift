#if os(macOS)
import SwiftUI

/// The parts of setting up your server that open as pages from their rows in Settings ▸ Server.
/// Accounts opens as a sheet instead, the same one as for any server you administer.
enum HostSettingsPage: Hashable {
  case audience
  case appearance
  case onThisMac
  case advanced
}

/// Who can join, as one choice, as AirDrop has it: people on this network, anyone you give the link
/// to, wherever they are, or everyone, from trackers' lists of servers.
enum HostReach: Hashable, CaseIterable {
  case network
  case link
  case everyone

  var name: String {
    switch self {
    case .network:
      "People on your network"
    case .link:
      "Anyone with your link"
    case .everyone:
      "Everyone"
    }
  }
}

extension HotlineServerConfiguration {
  /// Who can join: anyone with the link once the internet's let in, and everyone once it's listed
  /// on trackers too. Showing it to nearby Macs with Bonjour is set apart, in Advanced, and on for
  /// all three.
  var hostReach: HostReach {
    get {
      if self.listsOnTrackers {
        return .everyone
      }
      return self.internet.isOn ? .link : .network
    }
    set {
      self.internet.isOn = newValue != .network
      self.listsOnTrackers = newValue == .everyone
    }
  }
}

// MARK: - Audience

/// Who can join: the choice, what goes with it, the internet, a domain name and trackers, and
/// whether guests can.
struct HostAudiencePage: View {
  let host: ServerHost

  @State private var showingInternet = false
  @State private var choosingName = false
  /// Whether a domain name's being chosen to turn using one on, which it is if one was.
  @State private var turningOnName = false
  @State private var editingTrackers = false
  /// Whether trackers are being chosen for everyone to find it, which they can if any are.
  @State private var turningOnTrackers = false

  var body: some View {
    let reach = self.host.configuration.hostReach
    Form {
      Section {
        // Not shown on the network, it's found by its link there too.
        let nearby = self.host.configuration.advertisesOnNetwork ? "Macs nearby find it in Hotline." : "Macs nearby join with your link."
        HostReachChoice(symbol: "wifi", color: .teal, reach: .network, caption: nearby, isChosen: reach == .network) {
          self.choose(.network)
        }
        HostReachChoice(symbol: "link", color: .blue, reach: .link, caption: "Friends anywhere join with your link.", isChosen: reach == .link) {
          self.choose(.link)
        }
        HostReachChoice(symbol: "globe", color: .green, reach: .everyone, caption: "Listed on trackers, for anyone to find.", isChosen: reach == .everyone) {
          self.choose(.everyone)
        }
      }

      if reach != .network {
        Section {
          LabeledContent {
            HostInfoButton(help: "Internet Details") {
              self.showingInternet = true
            }
          } label: {
            Text("Internet")
            HostInternetSummary(host: self.host)
          }
          HostSwitchRow(title: "Domain name", isOn: self.usesName, help: "Choose a Domain Name") {
            self.choosingName = true
          } subtitle: {
            HostNameSummary(host: self.host)
          }
        }
      }

      if reach == .everyone {
        Section {
          LabeledContent {
            HostInfoButton(help: "Choose Trackers") {
              self.editingTrackers = true
            }
          } label: {
            Text("Trackers")
            Text(self.trackersSummary)
          }
        }
      }

      Section {
        Toggle(isOn: self.host.binding(\.advertisesOnNetwork)) {
          Text("Show on local network")
          Text("Nearby Macs find it with Bonjour.")
        }
        Toggle(isOn: self.host.binding(\.allowsGuests)) {
          Text("Allow guests")
          Text("People can join without an account.")
        }
      }
    }
    .formStyle(.grouped)
    .navigationTitle("Audience")
    .sheet(isPresented: self.$showingInternet) {
      HostInternetSheet(host: self.host)
    }
    .sheet(isPresented: self.$choosingName, onDismiss: {
      // Turned on to choose one, it's on if one was.
      if self.turningOnName {
        let uses = self.host.canUseDomain
        self.host.update { $0.internet.usesName = uses }
      }
      self.turningOnName = false
    }) {
      HostNameSheet(host: self.host)
    }
    .sheet(isPresented: self.$editingTrackers, onDismiss: {
      // Chosen for everyone to find it, they can if any were.
      if self.turningOnTrackers, !self.host.configuration.trackers.isEmpty {
        self.host.update { $0.hostReach = .everyone }
      }
      self.turningOnTrackers = false
    }) {
      HostTrackersSheet(host: self.host)
    }
  }

  /// Chooses who can join. Everyone needs trackers to be listed on, which are chosen first when
  /// there are none.
  private func choose(_ reach: HostReach) {
    if reach == .everyone, self.host.configuration.trackers.isEmpty {
      self.turningOnTrackers = true
      self.editingTrackers = true
      return
    }
    self.host.update { $0.hostReach = reach }
  }

  /// Using a domain name, which has one chosen first when there isn't one to use.
  private var usesName: Binding<Bool> {
    Binding {
      self.host.configuration.internet.usesName
    } set: { uses in
      if uses, !self.host.canUseDomain {
        self.turningOnName = true
        self.choosingName = true
      } else {
        self.host.update { $0.internet.usesName = uses }
      }
    }
  }

  private var trackersSummary: String {
    let trackers = self.host.configuration.trackers
    guard let first = trackers.first else {
      return "None yet"
    }
    return trackers.count == 1 ? first.host : "\(first.host) and \(trackers.count - 1) more"
  }
}

/// One choice of who can join, with its icon, what it means, and a check while it's chosen.
private struct HostReachChoice: View {
  let symbol: String
  let color: Color
  let reach: HostReach
  let caption: String
  let isChosen: Bool
  let choose: () -> Void

  var body: some View {
    Button(action: self.choose) {
      HStack(spacing: 12) {
        Image(systemName: self.symbol)
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 32, height: 32)
          .background(Circle().fill(self.color.gradient))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(self.reach.name)
          Text(self.caption)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        Image(systemName: self.isChosen ? "checkmark.circle.fill" : "circle")
          .font(.title3)
          .foregroundStyle(self.isChosen ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
          .accessibilityHidden(true)
      }
      .padding(.vertical, 3)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(self.isChosen ? [.isButton, .isSelected] : .isButton)
  }
}

// MARK: - Appearance

/// What people see of your server: its name and description, in lists of servers, then its banner
/// and agreement, as they come in.
struct HostAppearancePage: View {
  let host: ServerHost

  @State private var editingAgreement = false
  @State private var choosingBanners = false

  var body: some View {
    let configuration = self.host.configuration
    Form {
      Section {
        // No longer than every place they go shows whole: the local network, and trackers.
        DeferredTextField(title: "Name", text: self.host.binding(\.name), cleanUp: HotlineServerConfiguration.cleanedName, limit: HotlineServerConfiguration.fittingName)
        DeferredTextField(title: "Description", text: self.host.binding(\.description), prompt: Text("What it's about"), cleanUp: HotlineServerConfiguration.cleanedDescription, limit: HotlineServerConfiguration.fittingDescription)
      }
      Section {
        Toggle(isOn: self.showsBanner) {
          Text("Banner")
          Text("Displayed to visitors in the server toolbar.")
        }
        // While it's on, the banners themselves, in the order they're shown, to add to, take
        // away from, and drag into another order.
        if configuration.showsBanner {
          ForEach(configuration.banners) { banner in
            HostBannerRow(host: self.host, banner: banner)
          }
          // Said as a sentence: "Change in order every 5 minutes".
          if configuration.banners.count > 1 {
            HStack(spacing: 6) {
              Text("Change")
              Picker("Order", selection: self.host.binding(\.bannerOrder)) {
                Text("in order")
                  .tag(HotlineServerConfiguration.BannerOrder.inOrder)
                Text("randomly")
                  .tag(HotlineServerConfiguration.BannerOrder.random)
              }
              .labelsHidden()
              .fixedSize()
              Text("every")
              Picker("How Often", selection: self.host.binding(\.bannerInterval)) {
                ForEach(HostBannerInterval.choices, id: \.interval) { choice in
                  Text(choice.name)
                    .tag(choice.interval)
                }
                if !HostBannerInterval.choices.contains(where: { $0.interval == configuration.bannerInterval }) {
                  Text(HostBannerInterval.name(configuration.bannerInterval))
                    .tag(configuration.bannerInterval)
                }
              }
              .labelsHidden()
              .fixedSize()
              Spacer(minLength: 0)
            }
          }
          HStack {
            // As small as the rows' descriptions, with "468 × 60" kept together when it wraps.
            Text("Banner image dimensions are 468\u{00A0}×\u{00A0}60")
              .font(.subheadline)
              .foregroundStyle(.secondary)
            Spacer()
            Button("Add Banner Image…") {
              self.choosingBanners = true
            }
          }
        }
      }
      Section {
        HostSwitchRow(title: "Agreement", isOn: self.showsAgreement, help: "Edit the Agreement", symbol: "square.and.pencil") {
          self.editingAgreement = true
        } subtitle: {
          // An agreement's first line kept to one, and what it's for, when there isn't one, whole.
          Text(self.agreementSummary)
            .lineLimit(self.hasAgreement ? 1 : nil)
        }
      }
    }
    .formStyle(.grouped)
    .navigationTitle("Appearance")
    .sheet(isPresented: self.$editingAgreement) {
      HostAgreementSheet(agreement: self.host.configuration.agreement) { agreement in
        self.host.update { $0.agreement = agreement }
      }
    }
    .fileImporter(isPresented: self.$choosingBanners, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
      if case .success(let urls) = result {
        Task {
          await self.host.addBanners(from: urls)
        }
      }
    }
  }

  /// Showing the agreement, which has it written first when there isn't one: saving the first
  /// turns it on.
  private var showsAgreement: Binding<Bool> {
    Binding {
      self.host.configuration.showsAgreement
    } set: { shows in
      if shows, self.host.configuration.agreement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        self.editingAgreement = true
      } else {
        self.host.update { $0.showsAgreement = shows }
      }
    }
  }

  /// Showing a banner, which has pictures chosen first when there are none: the first turns it on.
  private var showsBanner: Binding<Bool> {
    Binding {
      self.host.configuration.showsBanner
    } set: { shows in
      if shows, self.host.configuration.banners.isEmpty {
        self.choosingBanners = true
      } else {
        self.host.update { $0.showsBanner = shows }
      }
    }
  }

  /// Whether there's an agreement written, whose first line the row shows.
  private var hasAgreement: Bool {
    !self.host.configuration.agreement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// The agreement's first line, styled as it's written, or what it's for, when there isn't one.
  private var agreementSummary: AttributedString {
    let agreement = self.host.configuration.agreement.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let line = agreement.components(separatedBy: .newlines).first, !line.isEmpty else {
      return AttributedString("Shown to people before they connect to your server. For server info, rules, conduct, etc.")
    }
    return (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
  }
}

/// A banner, as people see it, with the way to take it away, dragged onto another to go where it
/// is in the order.
private struct HostBannerRow: View {
  let host: ServerHost
  let banner: HotlineServerConfiguration.Banner

  var body: some View {
    HStack(spacing: 10) {
      // As wide as the row lets it be, and as tall as a banner that wide, whatever the picture's
      // own size.
      Color.clear
        .aspectRatio(468.0 / 60.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .overlay {
          HostBannerPreview(url: self.host.bannerURL(self.banner))
        }
        .clipShape(.rect(cornerRadius: 4))
        .help(self.banner.name)
        .accessibilityLabel(self.banner.name)
        // Dragging, for VoiceOver.
        .accessibilityActions {
          if self.canMove(by: -1) {
            Button("Move Up") {
              self.move(by: -1)
            }
          }
          if self.canMove(by: 1) {
            Button("Move Down") {
              self.move(by: 1)
            }
          }
        }
      Button {
        self.host.removeBanner(self.banner)
      } label: {
        Image(systemName: "minus.circle.fill")
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.borderless)
      .help("Remove Banner")
      .accessibilityLabel("Remove \(self.banner.name)")
    }
    .contextMenu {
      Button("Move Up") {
        self.move(by: -1)
      }
      .disabled(!self.canMove(by: -1))
      Button("Move Down") {
        self.move(by: 1)
      }
      .disabled(!self.canMove(by: 1))
      Divider()
      Button("Remove") {
        self.host.removeBanner(self.banner)
      }
    }
    .draggable(self.banner.id.uuidString)
    .dropDestination(for: String.self) { dropped, _ in
      self.move(dropped.first)
    }
  }

  /// Where this banner is among them.
  private var index: Int? {
    self.host.configuration.banners.firstIndex { $0.id == self.banner.id }
  }

  /// Whether there's a place for this banner that many places up (-1) or down (1).
  private func canMove(by offset: Int) -> Bool {
    guard let index = self.index else {
      return false
    }
    return self.host.configuration.banners.indices.contains(index + offset)
  }

  /// Moves this banner that many places up (-1) or down (1).
  private func move(by offset: Int) {
    guard let index = self.index, self.canMove(by: offset) else {
      return
    }
    self.move(from: index, to: index + offset)
  }

  /// Moves the banner dropped here to where this one is.
  private func move(_ dropped: String?) -> Bool {
    let banners = self.host.configuration.banners
    guard let dropped, let from = banners.firstIndex(where: { $0.id.uuidString == dropped }),
          let to = self.index, from != to else {
      return false
    }
    self.move(from: from, to: to)
    return true
  }

  /// Moves the banner at one place to another, before what's there when it came from below, and
  /// after it when it came from above.
  private func move(from: Int, to: Int) {
    self.host.moveBanners(from: IndexSet(integer: from), to: from < to ? to + 1 : to)
  }
}

/// How often banners can change, when there are several, from a minute to an hour.
enum HostBannerInterval {
  /// Lowercase, as they're said in the middle of a sentence.
  static let choices: [(name: String, interval: Duration)] = [
    ("minute", .seconds(60)), ("5 minutes", .seconds(300)), ("15 minutes", .seconds(900)),
    ("30 minutes", .seconds(1_800)), ("hour", .seconds(3_600)),
  ]

  /// How often, as the choices put it, as "5 minutes".
  static func name(_ interval: Duration) -> String {
    if let choice = self.choices.first(where: { $0.interval == interval }) {
      return choice.name
    }
    return interval.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
  }
}

// MARK: - On This Mac

/// How your server fits in on this Mac: keeping it awake, and being in the menu bar. Opening at
/// login is Hotline's own, in General.
struct HostOnThisMacPage: View {
  let host: ServerHost

  var body: some View {
    Form {
      Section {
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
        HostFootnote("Your server comes back on with Hotline, if it was on when Hotline quit. To open Hotline at login, turn that on in General.")
      }
    }
    .formStyle(.grouped)
    .navigationTitle("On This Mac")
  }
}

// MARK: - Advanced

/// What's set once and left alone: older apps, the ports, how long activity's kept, the server's
/// certificate, and backing it up, to keep a copy, or to move it to another Mac.
struct HostAdvancedPage: View {
  let host: ServerHost

  @State private var exporting = false
  @State private var importing = false

  var body: some View {
    Form {
      Section {
        Toggle(isOn: self.host.binding(\.allowsOlderApps)) {
          Text("Allow older Hotline apps")
          Text(self.host.canChangeListening ? "They can't connect securely." : "Turn off your server to change this.")
        }
        .disabled(!self.host.canChangeListening)
        LabeledContent {
          Button("Show Certificate") {
            Task {
              do {
                ServerTrust.showCertificate(try await self.host.certificateToShow())
              } catch {
                self.host.problem = ServerHost.describe(error)
              }
            }
          }
        } label: {
          Text("Certificate")
          Text("Lets Hotline warn people if another server pretends to be yours.")
        }
      } header: {
        Text("Connections")
      }

      Section {
        TextField("Port", value: self.portBinding(\.port), format: .number.grouping(.never))
        TextField("Secure port", value: self.portBinding(\.encryption.port), format: .number.grouping(.never))
      } header: {
        Text("Ports")
      } footer: {
        HostFootnote(self.host.canChangeListening
          ? "File transfers use the port after each of these."
          : "Turn off your server to change its ports. File transfers use the port after each of these.")
      }
      .disabled(!self.host.canChangeListening)

      Section {
        Picker("Keep activity", selection: self.host.binding(\.activityDays)) {
          ForEach(self.keptForChoices, id: \.days) { choice in
            Text(choice.name)
              .tag(choice.days)
          }
        }
        // Off, and can't be turned on, while no activity's kept at all, as it's kept there.
        let keepsActivity = self.host.configuration.activityDays > 0
        Toggle(isOn: Binding {
          keepsActivity && self.host.configuration.recordsChat
        } set: { records in
          self.host.update { $0.recordsChat = records }
        }) {
          Text("Record public chat")
          Text("Public chat is recorded in Activity. Private chats and messages are not recorded.")
        }
        .disabled(!keepsActivity)
      } header: {
        HStack {
          Text("Activity")
          Spacer()
          HostActivityButton(host: self.host, title: "Show Activity")
        }
      }

      Section {
        LabeledContent {
          Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([self.host.folder.url])
          }
        } label: {
          Text("Server folder")
          Text("Time Machine backs it up with your Mac.")
        }
        LabeledContent {
          HStack {
            Button("Export…") {
              self.exporting = true
            }
            Button("Import…") {
              self.importing = true
            }
          }
        } label: {
          Text("A copy in one file")
          Text("Locked with a password, to keep or move.")
        }
      } header: {
        Text("Backup")
      }
    }
    .formStyle(.grouped)
    .navigationTitle("Advanced")
    .sheet(isPresented: self.$exporting) {
      HostExportSheet(host: self.host)
    }
    .sheet(isPresented: self.$importing) {
      HostImportSheet(host: self.host)
    }
  }

  /// A port, kept to those a server can listen on, as each one's transfers are on the one after.
  private func portBinding(_ keyPath: WritableKeyPath<HotlineServerConfiguration, UInt16>) -> Binding<Int> {
    Binding {
      Int(self.host.configuration[keyPath: keyPath])
    } set: { value in
      let allowed = HotlineServerConfiguration.portsAllowed
      let port = UInt16(min(max(value, Int(allowed.lowerBound)), Int(allowed.upperBound)))
      self.host.update { $0[keyPath: keyPath] = port }
    }
  }

  /// How long activity can be kept, not at all included, with what it's kept for now, if that's
  /// none of them.
  private var keptForChoices: [(days: Int, name: String)] {
    var choices = [(0, "Never"), (7, "For 1 Week"), (30, "For 30 Days"), (90, "For 90 Days"), (365, "For 1 Year")]
    let days = self.host.configuration.activityDays
    if !choices.contains(where: { $0.0 == days }) {
      choices.append((days, days == 1 ? "For 1 Day" : "For \(days) Days"))
      choices.sort { $0.0 < $1.0 }
    }
    return choices.map { (days: $0.0, name: $0.1) }
  }
}
#endif
