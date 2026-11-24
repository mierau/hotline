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
  @State private var editingBanners = false

  var body: some View {
    Form {
      Section {
        // No longer than every place they go shows whole: the local network, and trackers.
        DeferredTextField(title: "Name", text: self.host.binding(\.name), cleanUp: HotlineServerConfiguration.cleanedName, limit: HotlineServerConfiguration.fittingName)
        DeferredTextField(title: "Description", text: self.host.binding(\.description), prompt: Text("What it's about"), cleanUp: HotlineServerConfiguration.cleanedDescription, limit: HotlineServerConfiguration.fittingDescription)
      }
      Section {
        HostSwitchRow(title: "Banner", isOn: self.showsBanner, help: "Choose Banners") {
          self.editingBanners = true
        } subtitle: {
          Text(self.bannerSummary)
        }
        HostSwitchRow(title: "Agreement", isOn: self.showsAgreement, help: "Write the Agreement") {
          self.editingAgreement = true
        } subtitle: {
          Text(self.agreementSummary)
            .lineLimit(1)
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
    .sheet(isPresented: self.$editingBanners) {
      HostBannersSheet(host: self.host)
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
        self.editingBanners = true
      } else {
        self.host.update { $0.showsBanner = shows }
      }
    }
  }

  /// The agreement's first line, styled as it's written, or what it's for, when there isn't one.
  private var agreementSummary: AttributedString {
    let agreement = self.host.configuration.agreement.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let line = agreement.components(separatedBy: .newlines).first, !line.isEmpty else {
      return AttributedString("Shown to everyone before they come in.")
    }
    return (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
  }

  private var bannerSummary: String {
    let configuration = self.host.configuration
    switch configuration.banners.count {
    case 0:
      return "Shown at the top of everyone's window."
    case 1:
      return "1 picture"
    case let count:
      return "\(count) pictures · changes every \(HostBannersSheet.intervalName(configuration.bannerInterval).lowercased())"
    }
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
          Button("Show Certificate") {
            if let certificate = self.host.certificate {
              ServerTrust.showCertificate(certificate)
            }
          }
          .disabled(self.host.certificate == nil)
        } label: {
          Text("Certificate")
          Text(self.host.certificate == nil ? "Made when your server first turns on." : "Hotline remembers it, to warn of impostors.")
        }
      } header: {
        Text("Secure Connections")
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
