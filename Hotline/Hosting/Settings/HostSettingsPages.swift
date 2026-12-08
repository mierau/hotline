#if os(macOS)
import SwiftUI

/// The parts of setting up your server that open as pages from their rows in Settings ▸ Server.
/// Accounts opens as a sheet instead, the same one as for any server you administer.
enum HostSettingsPage: Hashable {
  case audience
  case appearance
  case files
  case board
  case news
  case advanced
}

/// Who can join, as one choice, as AirDrop has it: people on this network, your community, who
/// reach it from wherever they are with its address, or everyone, from trackers' lists of servers.
enum HostReach: Hashable, CaseIterable {
  case network
  case community
  case everyone

  /// Its name, as Audience's choices have it, as AirDrop's do, in sentence case, as it reads
  /// better there (the user's call), and as the main page's Audience row says it too.
  var name: String {
    switch self {
    case .network:
      "Just your network"
    case .community:
      "Just your community"
    case .everyone:
      "Everyone"
    }
  }

  /// Its icon, in Audience, and on the main page's Audience row, which shows what's chosen.
  var symbol: String {
    switch self {
    case .network:
      "house.fill"
    case .community:
      "person.3.fill"
    case .everyone:
      "globe.americas.fill"
    }
  }

  /// How big its symbol's drawn, against the house: smaller for the three people, as they're wide,
  /// and bigger for the globe, as a round symbol looks smaller than a square one as wide, so each
  /// looks as big as the others in the same shape.
  var symbolScale: CGFloat {
    switch self {
    case .network:
      1
    case .community:
      0.8
    case .everyone:
      1.2
    }
  }

  var color: Color {
    switch self {
    case .network:
      .orange
    case .community:
      .blue
    case .everyone:
      .green
    }
  }
}

extension HotlineServerConfiguration {
  /// Who can join: your community, from anywhere, once the internet's let in, and everyone once
  /// it's listed on trackers too. Showing it to nearby Macs with Bonjour is a switch of its own,
  /// under these, for all three.
  var hostReach: HostReach {
    get {
      if self.listsOnTrackers {
        return .everyone
      }
      return self.internet.isOn ? .community : .network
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
  @State private var editingTrackers = false
  /// How many from outside your network would be disconnected by making it just for your
  /// network, while that's being asked.
  @State private var outsidersToDisconnect: Int?
  @State private var showingBans = false
  /// Who's banned, for the row that opens them, as it says who.
  @State private var bans: [HotlineServerBan] = []

  /// Where people on this network reach it, or will, with the address in it.
  private var networkAddressText: Text {
    guard let address = self.host.networkAddress else {
      return Text("Connect this Mac to a network to share your server on it.")
    }
    return self.host.isRunning
      ? hostReachedAt("Your server is accessible on your network", address)
      : hostReachedAt("Your server will be accessible on your network", address)
  }

  var body: some View {
    let reach = self.host.configuration.hostReach
    Form {
      Section("Who can reach your server") {
        HostReachChoice(reach: .network, caption: "Only people on your local network can connect. Great for home or office servers.", isChosen: reach == .network) {
          self.choose(.network)
        }
        // Unlisted isn't private: anyone with the address can come in, unless guests can't.
        let community = self.host.configuration.allowsGuests
          ? "Anyone with your server's address can join. Great for friends and communities."
          : "Only people with an account can join. Great for private communities."
        HostReachChoice(reach: .community, caption: community, isChosen: reach == .community) {
          self.choose(.community)
        }
        HostReachChoice(reach: .everyone, caption: "Listed on Hotline trackers for anyone to find. Great for public communities.", isChosen: reach == .everyone) {
          self.choose(.everyone)
        }
      }

      if reach != .network {
        let hasDomain = self.host.configuration.internet.hasDomain
        Section {
          // What it is, and how it's going under it, with the address in that. It opens Internet
          // Access, as there's more to see and set there, including the address to copy.
          HostDisclosureRow(help: "Show Internet Access") {
            self.showingInternet = true
          } label: {
            Text("Internet address")
            HostInternetSummary(host: self.host)
          }
          // Once one's set up: whether it's used, as it says, and the way to change it or stop
          // using it, in the sheet it opens.
          if hasDomain {
            HostDisclosureRow(help: "Change the Domain Name") {
              self.choosingName = true
            } label: {
              Text("Domain name")
              HostNameSummary(host: self.host)
            } accessory: {
              // While DuckDNS is told where it is, or your own domain's checked.
              if hostIsWorkingOnDomain(self.host) {
                HostDelayedSpinner(label: "Updating")
              }
            }
          }
        } footer: {
          // Until one's set up, the way to set one up, under the address it'd stand for, rather
          // than a row saying there's none, as Clear Board… is under the board.
          if !hasDomain {
            HStack {
              Spacer()
              Button("Set Up Domain Name…") {
                self.choosingName = true
              }
            }
          }
        }
      } else {
        // As the internet address is: what it is, and where under it, with the address in that.
        // It opens nothing, as there's nothing more to set, and it's copied with the link on the
        // main page, or by selecting it.
        Section {
          LabeledContent {
            EmptyView()
          } label: {
            Text("Network address")
            self.networkAddressText
              .textSelection(.enabled)
          }
        }
      }

      if reach == .everyone {
        Section {
          HostDisclosureRow(help: "Choose Trackers") {
            self.editingTrackers = true
          } label: {
            Text("Trackers")
            self.trackersStatus
          }
          // Each asked for its list, unless it was a moment ago, for the row to say how they are.
          .task(id: self.host.configuration.trackers) {
            await self.host.checkTrackers(ifOlderThan: .seconds(120))
          }
        }
      }

      Section {
        Toggle(isOn: self.host.binding(\.advertisesOnNetwork)) {
          Text("Make discoverable")
          Text("Allow people on your network to find your server via Bonjour.")
        }
        Toggle(isOn: self.host.binding(\.allowsGuests)) {
          Text("Allow guests")
          Text("People can connect without an account.")
        }
      }

      // Who's kept out, by name or address, which opens the list of them to let back in, or to
      // ban more by hand.
      Section {
        HostDisclosureRow(help: "Show Banned") {
          self.showingBans = true
        } label: {
          Text("Banned")
          Text(self.bansSummary)
        }
      }

      // What people say, as everyone's shown it, from any app, as Hotline's own Privacy setting
      // does for the one person who has it on.
      Section {
        Toggle(isOn: self.host.binding(\.hidesOffensiveWords)) {
          Text("Hide offensive words")
          Text("Swearing and slurs are hidden for everyone.")
        }
      }
    }
    .formStyle(.grouped)
    .navigationTitle("Audience")
    .task(id: self.host.bansVersion) {
      self.bans = await self.host.bans()
    }
    .sheet(isPresented: self.$showingBans) {
      HostBansSheet(host: self.host)
    }
    .sheet(isPresented: self.$showingInternet) {
      HostInternetSheet(host: self.host)
    }
    .sheet(isPresented: self.$choosingName) {
      HostNameSheet(host: self.host)
    }
    .sheet(isPresented: self.$editingTrackers) {
      HostTrackersSheet(host: self.host)
    }
    // Making it just for your network disconnects anyone on from outside it.
    .alert("Switch to “Just your network”?", isPresented: Binding {
      self.outsidersToDisconnect != nil
    } set: { shown in
      if !shown {
        self.outsidersToDisconnect = nil
      }
    }) {
      Button("Switch", role: .destructive) {
        self.host.update { $0.hostReach = .network }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("^[\(self.outsidersToDisconnect ?? 0) person](inflect: true) connected from outside your network will be disconnected.")
    }
  }

  /// Chooses who can join. Everyone lists it on the trackers under it, which can be added whenever
  /// you like; until there are some, it isn't listed anywhere.
  private func choose(_ reach: HostReach) {
    // Asked first, when it would disconnect anyone.
    if reach == .network, self.host.isRunning, self.host.peopleOutsideNetwork > 0 {
      self.outsidersToDisconnect = self.host.peopleOutsideNetwork
      return
    }
    self.host.update { $0.hostReach = reach }
  }

  /// Who's banned, the newest first, by name, or their address when there's none: "Nobody", "Ada",
  /// "Ada and 203.0.113.0/24", or "Ada, Bea and 3 more".
  private var bansSummary: String {
    let names = self.bans.map { $0.name.flatMap { $0.isEmpty ? nil : $0 } ?? $0.address }
    switch names.count {
    case 0:
      return "Nobody"
    case 1:
      return names[0]
    case 2:
      return "\(names[0]) and \(names[1])"
    default:
      return "\(names[0]), \(names[1]) and \(names.count - 2) more"
    }
  }

  /// The trackers, and how many of them aren't answering, or aren't listing your server yet, as
  /// they were when they were last asked: "hltracker.com and 1 more. 1 isn't responding."
  private var trackersStatus: Text {
    var offline = 0
    var unlisted = 0
    for tracker in self.host.configuration.trackers {
      switch self.host.trackerChecks[tracker.id] {
      case .offline?:
        offline += 1
      case .online(_, false)?:
        unlisted += 1
      default:
        break
      }
    }
    let summary = self.trackersSummary
    if offline > 0 {
      let problem = Text(offline == 1 ? "1 isn't responding." : "\(offline) aren't responding.").foregroundStyle(.orange)
      return Text("\(summary). \(problem)")
    }
    if unlisted > 0 {
      let problem = Text(unlisted == 1 ? "1 isn't listing your server yet." : "\(unlisted) aren't listing your server yet.").foregroundStyle(.orange)
      return Text("\(summary). \(problem)")
    }
    return Text(summary)
  }

  private var trackersSummary: String {
    let trackers = self.host.configuration.trackers
    guard let first = trackers.first else {
      return "None yet. Add one to list your server."
    }
    return trackers.count == 1 ? first.address : "\(first.address) and \(trackers.count - 1) more"
  }
}

/// One choice of who can join, with its icon, what it means, and a check in the icon's color while
/// it's chosen.
private struct HostReachChoice: View {
  let reach: HostReach
  let caption: String
  let isChosen: Bool
  let choose: () -> Void

  var body: some View {
    Button(action: self.choose) {
      HStack(spacing: 12) {
        Image(systemName: self.reach.symbol)
          .font(.system(size: 15 * self.reach.symbolScale, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 32, height: 32)
          .background(Circle().fill(self.reach.color.gradient))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          // Semibold while it's chosen, as its check is filled in.
          Text(self.reach.name)
            .fontWeight(self.isChosen ? .semibold : .regular)
          Text(self.caption)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        Image(systemName: self.isChosen ? "checkmark.circle.fill" : "circle")
          .font(.title3)
          // In the color of its icon, which ties the check to the choice it's for.
          .foregroundStyle(self.isChosen ? AnyShapeStyle(self.reach.color.gradient) : AnyShapeStyle(.tertiary))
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
  /// Pictures just chosen that couldn't be made banners of, to say so at once.
  @State private var unusable: [String] = []

  var body: some View {
    let configuration = self.host.configuration
    Form {
      Section {
        // No longer than every place they go shows whole: the local network, and trackers. The
        // description's onto as many lines as it takes, as one can be a few sentences.
        DeferredTextField(title: "Name", text: self.host.binding(\.name), cleanUp: HotlineServerConfiguration.cleanedName, limit: HotlineServerConfiguration.fittingName)
        DeferredTextField(title: "Description", text: self.host.binding(\.description), prompt: Text("What it's about"), cleanUp: HotlineServerConfiguration.cleanedDescription, limit: HotlineServerConfiguration.fittingDescription, axis: .vertical)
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
          // Said as a sentence, centered under the banners: "Change in order every 5 minutes".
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
            }
            .frame(maxWidth: .infinity)
          }
          HStack {
            // As small as the rows' descriptions, with "468 × 60" kept together, and "GIF images",
            // so it doesn't wrap with a word alone.
            Text("Banners are 468\u{00A0}×\u{00A0}60 pictures or animated GIF\u{00A0}images.")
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
        // Edited while it's on. Turning it on with none written opens the editor too.
        HostControlRow {
          Text("Agreement")
          // An agreement's first line kept to one, and what it's for, when there isn't one, whole.
          Text(self.agreementSummary)
            .lineLimit(self.hasAgreement ? 1 : nil)
        } controls: {
          HStack(spacing: 10) {
            if configuration.showsAgreement {
              Button("Edit…") {
                self.editingAgreement = true
              }
              .help("Edit the Agreement")
            }
            Toggle("Agreement", isOn: self.showsAgreement)
              .labelsHidden()
              .toggleStyle(.switch)
          }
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
          self.unusable = await self.host.addBanners(from: urls)
        }
      }
    }
    // Said as they're chosen, and gone once read.
    .alert(self.unusableTitle, isPresented: Binding {
      !self.unusable.isEmpty
    } set: { shown in
      if !shown {
        self.unusable = []
      }
    }) {
      Button("OK") {}
    } message: {
      Text(self.unusableMessage)
    }
  }

  private var unusableTitle: String {
    if self.unusable.count == 1, let name = self.unusable.first {
      return "Hotline couldn't use “\(name)” as a banner."
    }
    return "Hotline couldn't use \(self.unusable.count) of those pictures as banners."
  }

  private var unusableMessage: String {
    if self.unusable.count == 1 {
      return "It may be damaged, or a kind of picture Hotline doesn't support."
    }
    let names = self.unusable.map { "“\($0)”" }.formatted(.list(type: .and))
    return "\(names) may be damaged, or kinds of pictures Hotline doesn't support."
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
  private func move(_ dropped: String?) {
    let banners = self.host.configuration.banners
    guard let dropped, let from = banners.firstIndex(where: { $0.id.uuidString == dropped }),
          let to = self.index, from != to else {
      return
    }
    self.move(from: from, to: to)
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

// MARK: - Advanced

/// What's set once and left alone: how people connect (classic Hotline, the server's certificate and
/// the ports), how long activity's kept, and backing it up, to keep a copy, or to move it to another
/// Mac.
struct HostAdvancedPage: View {
  let host: ServerHost

  @State private var exporting = false
  @State private var importing = false

  var body: some View {
    Form {
      // How people connect: classic Hotline without encryption, and everyone else securely, which
      // the certificate's for.
      Section {
        Toggle(isOn: self.host.binding(\.allowsOlderApps)) {
          Text("Allow classic Hotline users")
          Text(self.host.canChangeListening ? "Classic Hotline connections are not secure and all chat, news, and files are sent to them in plain text." : "Stop your server to change this.")
        }
        .disabled(!self.host.canChangeListening)
        HostControlRow {
          Text("Certificate")
          Text("Lets Hotline warn people if another server pretends to be yours.")
        } controls: {
          Button("Show Certificate") {
            Task {
              do {
                ServerTrust.showCertificate(try await self.host.certificateToShow())
              } catch {
                self.host.problem = ServerHost.problem(error)
              }
            }
          }
        }
      } header: {
        Text("Connections")
      }

      // The classic port's used even while classic Hotline isn't let in: Macs nearby find the server
      // there with Bonjour, whose record points Hotline at the secure port, and classic Hotline is
      // turned away there.
      Section {
        // Emptied, each goes back to the port Hotline uses unless told otherwise, which it shows
        // while it's empty.
        TextField("Secure port", value: self.portBinding(\.encryption.port, default: HotlinePorts.DefaultTLSPort), format: .number.grouping(.never), prompt: Text(verbatim: String(HotlinePorts.DefaultTLSPort)))
        TextField("Classic port", value: self.portBinding(\.port, default: HotlinePorts.DefaultServerPort), format: .number.grouping(.never), prompt: Text(verbatim: String(HotlinePorts.DefaultServerPort)))
      } header: {
        Text("Ports")
      } footer: {
        HostFootnote(self.host.canChangeListening
          ? "File transfers use the port after each of these."
          : "Stop your server to change its ports. File transfers use the port after each of these.")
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
        HostControlRow {
          Text("Server folder")
          Text("Its settings, accounts, banners and activity.")
        } controls: {
          Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([self.host.folder.url])
          }
        }
        HostControlRow {
          Text("A copy in one file")
          Text("Locked with a password, to keep or move.")
        } controls: {
          HStack {
            Button("Export…") {
              self.exporting = true
            }
            Button("Import…") {
              self.importing = true
            }
          }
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
  /// A port as it's typed: within the ports a server can use, or its default once it's emptied.
  private func portBinding(_ keyPath: WritableKeyPath<HotlineServerConfiguration, UInt16>, default standard: Int) -> Binding<Int?> {
    Binding {
      Int(self.host.configuration[keyPath: keyPath])
    } set: { value in
      let allowed = HotlineServerConfiguration.portsAllowed
      let port = UInt16(min(max(value ?? standard, Int(allowed.lowerBound)), Int(allowed.upperBound)))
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
