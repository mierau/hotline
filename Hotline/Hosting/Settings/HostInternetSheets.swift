#if os(macOS)
import SwiftUI

// MARK: - Summaries

/// A sentence saying where people reach the server, with the address in it standing out from the
/// gray around it, as macOS's Sharing settings say where a Mac's reached: "… at micro.local". It
/// ends with the address, without a period, which could be copied, or typed, as part of it.
func hostReachedAt(_ start: String, _ address: String) -> Text {
  Text("\(start) at \(Text(address).foregroundStyle(.primary))")
}

/// Whether the domain's being pointed at the server, or checked, which takes a moment, as a spinner
/// beside it says.
@MainActor
func hostIsWorkingOnDomain(_ host: ServerHost) -> Bool {
  guard host.configuration.internet.usesName else {
    return false
  }
  if case .updating = host.internet.nameStatus {
    return true
  }
  return host.internet.domainStatus == .checking
}

/// A small spinner for something that's usually quick, shown only once it's taken half a second,
/// so one that's done by then doesn't flash. It keeps its place while it's waiting, so nothing
/// moves as it shows.
struct HostDelayedSpinner: View {
  let label: String

  @State private var isShown = false

  var body: some View {
    ProgressView()
      .controlSize(.small)
      .opacity(self.isShown ? 1 : 0)
      .task {
        try? await Task.sleep(for: .milliseconds(500))
        self.isShown = true
      }
      .accessibilityLabel(self.label)
  }
}

/// How letting people on the internet connect is going, with the address they reach it at, or
/// will, while it's known: its domain, while one's used, or its address. Not selectable, as a
/// click on its row opens Internet Access, which has it to copy.
struct HostInternetSummary: View {
  let host: ServerHost

  var body: some View {
    self.summary
      .task(id: HostLookAhead(host: self.host)) {
        await HostLookAhead.ask(self.host)
      }
  }

  @ViewBuilder
  private var summary: some View {
    let internet = self.host.internet
    switch internet.status {
    case .off:
      if !self.host.configuration.internet.isOn {
        Text("Hotline asks your router to let them in.")
      } else if let problem = internet.ahead?.problem {
        Text(HostInternetText.summary(of: problem))
          .foregroundStyle(.orange)
      } else if internet.ahead?.address != nil, let address = self.host.internetAddress {
        hostReachedAt("Your server will be accessible on the internet", address)
      } else {
        Text("Your server will be accessible on the internet.")
      }
    case .opening:
      Text(self.host.configuration.internet.forwardedByHand ? "Finding your address…" : "Asking your router…")
    case .open:
      if let address = self.host.internetAddress {
        hostReachedAt("Your server is accessible on the internet", address)
      } else {
        Text("Your server is accessible on the internet.")
      }
    case .failed(let failure, _):
      Text(HostInternetText.summary(of: failure))
        .foregroundStyle(.orange)
    }
  }
}

/// When Settings asks the router, ahead of the server being on, what address people on the internet
/// would reach it at: whenever it's showing that, while the server's off and on the internet.
struct HostLookAhead: Equatable {
  var isOn: Bool
  var isOff: Bool

  @MainActor
  init(host: ServerHost) {
    self.isOn = host.configuration.internet.isOn
    self.isOff = host.internet.status == .off
  }

  @MainActor
  static func ask(_ host: ServerHost) async {
    if host.configuration.internet.isOn, host.internet.status == .off {
      await host.internet.lookAhead()
    }
  }
}

/// Which kind of domain name is used, and how keeping it pointed at the server is going, without
/// the domain itself, as the internet address over it already says it: "DuckDNS, kept up to date",
/// or what needs putting right, in orange.
struct HostNameSummary: View {
  let host: ServerHost

  var body: some View {
    let settings = self.host.configuration.internet
    let internet = self.host.internet
    if !settings.hasDomain {
      Text("Not set up")
    } else if !settings.usesName {
      Text("Off")
    } else if case .failed(let reason) = internet.nameStatus {
      Text(reason)
        .foregroundStyle(.orange)
    } else if let domain = settings.ownDomain {
      // Your own, which may follow the server's address through DuckDNS, or point at it itself.
      let kept = settings.name != nil ? "Custom domain, kept up to date with DuckDNS" : nil
      switch internet.domainStatus {
      case .checked(.pointsElsewhere), .checked(.notFound):
        Text("\(domain.host) doesn't point to your server yet.")
          .foregroundStyle(.orange)
      case .checked(.pointsHere):
        Text(kept ?? "Custom domain, pointing to your server")
      default:
        Text(kept ?? "Custom domain")
      }
    } else {
      // The same while DuckDNS is told where it is, which takes a moment, as the spinner beside
      // it says.
      Text("DuckDNS, kept up to date")
    }
  }
}

// MARK: - Internet

/// Letting people on the internet connect, in detail, for the host to follow and put right: whether
/// they can, and what to do when they can't; the address they reach it at; and, when the router
/// can't let them through by itself, what to forward by hand, saying when that's done.
struct HostInternetSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    Form {
      Section {
        // Beside the headline, when that's all there is.
        HStack(alignment: self.explanation == nil && !self.canTryAgain ? .center : .top, spacing: 12) {
          self.icon
            .frame(width: 32, height: 28)
          VStack(alignment: .leading, spacing: 4) {
            Text(self.headline)
              .font(.headline)
            if let explanation = self.explanation {
              Text(explanation)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            // Once the router's settings are changed, as the explanation says.
            if self.canTryAgain {
              Button("Try Again") {
                self.host.internet.tryAgain()
              }
              .padding(.top, 6)
            }
          }
        }
        .padding(.vertical, 4)
      } header: {
        Text("Internet Access")
      }

      // The address itself, even with a domain name, as it's what the router forwards to, and
      // what people who connect see.
      if let address = self.host.internet.expectedAddress {
        Section {
          LabeledContent("Address") {
            HStack(spacing: 8) {
              Text(address)
                .textSelection(.enabled)
              HostCopyButton(text: address, help: "Copy Address")
            }
          }
        } footer: {
          HostFootnote("People who connect can see your home's address, as with any server.")
        }
      }

      if self.offersForwarding {
        Section {
          if let local = HostInternet.localAddress {
            LabeledContent("This Mac") {
              HStack(spacing: 8) {
                Text(local)
                  .textSelection(.enabled)
                HostCopyButton(text: local, help: "Copy This Mac's Address")
              }
            }
          }
          let configuration = self.host.configuration
          LabeledContent("Secure ports", value: Self.ports(configuration.encryption.port))
          if configuration.allowsOlderApps {
            LabeledContent("Classic ports", value: Self.ports(configuration.port))
          }
          Toggle("I forwarded the ports myself", isOn: self.host.binding(\.internet.forwardedByHand))
        } header: {
          Text("Forward the ports yourself")
        } footer: {
          HostFootnote("Routers often call this Port Forwarding or Virtual Server.")
        }
      }
    }
    .formStyle(.grouped)
    // As tall as what it says, as a grouped form sizes its sheet, taller with the ports to forward.
    .frame(width: 480)
    .task(id: HostLookAhead(host: self.host)) {
      await HostLookAhead.ask(self.host)
    }
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.dismiss()
        }
      }
    }
  }

  /// A port and the one after it, for its file transfers, as "TCP 5600 and 5601".
  static func ports(_ port: UInt16) -> String {
    "TCP \(port) and \(port &+ 1)"
  }

  /// What the router said, before the server's on, would stop people reaching it once it is.
  private var problemAhead: HotlineServerPortMapper.Failure? {
    self.host.configuration.internet.isOn && self.host.internet.status == .off ? self.host.internet.ahead?.problem : nil
  }

  private var byHand: Bool {
    self.host.configuration.internet.forwardedByHand
  }

  /// Whether the router can be asked again: when it couldn't open the ports, as it may once its
  /// settings are changed.
  private var canTryAgain: Bool {
    guard case .failed = self.host.internet.status else {
      return false
    }
    return !self.byHand
  }

  /// Whether what to forward by hand is shown: when it is, and when the router couldn't open the
  /// ports, or won't, being behind another, unless that's because the provider shares the
  /// address, which no forwarding gets past.
  private var offersForwarding: Bool {
    if self.byHand || self.problemAhead == .doubleNAT {
      return true
    }
    guard case .failed(let failure, _) = self.host.internet.status else {
      return false
    }
    if case .sharedAddress = failure {
      return false
    }
    return true
  }

  @ViewBuilder
  private var icon: some View {
    if self.host.internet.status == .opening {
      ProgressView()
        .controlSize(.small)
    } else {
      Image(systemName: self.symbol)
        .font(.title)
        .foregroundStyle(self.tint)
    }
  }

  private var symbol: String {
    if self.problemAhead != nil {
      return "exclamationmark.triangle.fill"
    }
    return switch self.host.internet.status {
    case .open:
      self.byHand ? "globe" : "checkmark.circle.fill"
    case .failed:
      "exclamationmark.triangle.fill"
    default:
      "globe"
    }
  }

  private var tint: Color {
    if self.problemAhead != nil {
      return .orange
    }
    return switch self.host.internet.status {
    case .open:
      self.byHand ? .secondary : .green
    case .failed:
      .orange
    default:
      .secondary
    }
  }

  private var headline: String {
    if let problem = self.problemAhead {
      return HostInternetText.summary(of: problem)
    }
    return switch self.host.internet.status {
    case .off:
      self.host.configuration.internet.isOn ? "Not on the internet yet" : "Only your network can connect"
    case .opening:
      self.byHand ? "Finding your address…" : "Asking your router…"
    case .open:
      // Ports forwarded by hand can't be checked from here, so it isn't said they work.
      self.byHand ? "Using the ports you forwarded" : "People on the internet can connect"
    case .failed(let failure, _):
      HostInternetText.summary(of: failure)
    }
  }

  /// What it means, and what to do, if anything.
  private var explanation: String? {
    if let problem = self.problemAhead {
      return HostInternetText.help(for: problem)
    }
    switch self.host.internet.status {
    case .off:
      guard self.host.configuration.internet.isOn else {
        return "Choose “Just your community” or “Everyone” in Audience to let people on the internet connect."
      }
      return self.byHand
        ? "When your server's on, people on the internet connect through the ports you forwarded."
        : "When your server's on, Hotline asks your router to let people on the internet connect."
    case .opening:
      return nil
    case .open:
      return self.byHand
        ? "Hotline can't check them from here. Ask someone outside your network to try your link."
        : "Your router lets them through to this Mac while your server's on."
    case .failed(let failure, _):
      return HostInternetText.help(for: failure)
    }
  }
}

/// What Internet Access says, by what came of asking the router.
enum HostInternetText {
  static func summary(of failure: HotlineServerPortMapper.Failure) -> String {
    switch failure {
    case .unsupported:
      "Your router is blocking access to your server"
    case .noAnswer:
      "Your router hasn't answered"
    case .doubleNAT:
      "Your router's behind another one"
    case .sharedAddress:
      "Your provider shares your address"
    case .portsMoved:
      "Your router opened other ports"
    case .other:
      "Your router couldn't be asked"
    }
  }

  /// What to do about it. The ports to forward, and this Mac's address, are listed below it.
  static func help(for failure: HotlineServerPortMapper.Failure) -> String {
    switch failure {
    case .unsupported, .noAnswer:
      "Turn on UPnP or NAT-PMP in your router's settings, then try again. Or forward the ports yourself, below."
    case .doubleNAT:
      "Put your provider's modem in bridge mode, or forward the ports below on both routers."
    case .sharedAddress:
      "People outside can't reach a shared address. Your provider may give you one of your own if you ask."
    case .portsMoved:
      "Hotline apps can't use them. Choose other ports in Advanced, or forward the ports yourself, below."
    case .other(let code):
      "Forward the ports yourself, below. (Error \(code))"
    }
  }
}

// MARK: - A Domain Name

/// Choosing the domain name people connect with, which stays the same when the server's address
/// changes: a free one from DuckDNS, which Hotline keeps pointed at the server, or one of the
/// host's own, or a name their router keeps up to date, which Hotline checks. Their own can follow
/// the server's address by pointing at a DuckDNS one, which Hotline keeps pointed here. It's a
/// grouped form, as Internet Access is, showing what's typed, where it points, and only while that
/// isn't here, how to point it here.
struct HostNameSheet: View {
  let host: ServerHost

  /// Which domain people connect with.
  enum Kind: Hashable {
    case duckDNS
    case own
  }

  @Environment(\.dismiss) private var dismiss
  @State private var kind: Kind
  @State private var name = ""
  @State private var token = ""
  @State private var ownDomain = ""
  /// Whether your own domain follows the server's address by pointing at a DuckDNS domain.
  @State private var followsWithDuckDNS = false
  /// Whether it did as the sheet opened, so its record was added for that.
  @State private var followedAtFirst = false
  @FocusState private var typingOwnDomain: Bool
  @State private var saving = false
  /// Whether stopping using the domain is being confirmed.
  @State private var confirmingStop = false
  /// What's wrong with the DuckDNS domain or its token, said under them.
  @State private var problem: String?
  /// What's wrong with your own domain, said under it.
  @State private var domainProblem: String?
  /// Where the domain typed as your own points, once it's been looked up.
  @State private var lookup: (domain: HotlineServerConfiguration.Domain, check: HostInternet.DomainCheck)?

  init(host: ServerHost) {
    self.host = host
    // The one in use, from the start, so it's never seen to change as the sheet opens.
    self._kind = State(initialValue: host.configuration.internet.ownDomain == nil ? .duckDNS : .own)
  }

  var body: some View {
    Form {
      switch self.kind {
      case .duckDNS:
        self.duckDNSSection
      case .own:
        self.ownDomainSections
      }
    }
    // As tall as what's in it, which a grouped form is by itself.
    .formStyle(.grouped)
    .frame(width: 480)
    .onAppear {
      let internet = self.host.configuration.internet
      self.name = internet.name?.label ?? ""
      self.token = internet.name == nil ? "" : self.host.folder.loadNameToken() ?? ""
      self.ownDomain = internet.ownDomain?.host ?? ""
      // Off to begin with, as a router can keep a name up to date, and on for one that's kept
      // here through DuckDNS.
      self.followsWithDuckDNS = internet.ownDomain != nil && internet.name != nil
      self.followedAtFirst = self.followsWithDuckDNS
      // What's wrong with DuckDNS now, to put right here.
      if case .failed(let reason) = self.host.internet.nameStatus {
        self.problem = reason
      }
    }
    .onChange(of: self.kind) { _, kind in
      self.problem = nil
      self.domainProblem = nil
      // Chosen, your own domain's typed in next, once its field's there.
      if kind == .own, self.ownDomain.isEmpty {
        Task {
          self.typingOwnDomain = true
        }
      }
    }
    .task(id: HostLookAhead(host: self.host)) {
      await HostLookAhead.ask(self.host)
    }
    // Looked up once typing pauses, then again every so often until it points here, so a record
    // that's just been added shows without asking.
    .task(id: LookupKey(domain: self.typedDomain, address: self.host.internet.expectedAddress)) {
      guard let domain = self.typedDomain, Self.duckDNSLabel(of: domain) == nil else {
        self.lookup = nil
        return
      }
      if self.lookup?.domain != domain {
        self.lookup = nil
      }
      let lookUp = self.host.internet.lookUp
      var wait = Duration.milliseconds(500)
      while true {
        do {
          try await Task.sleep(for: wait)
        } catch {
          return
        }
        let found = await lookUp(domain.host)
        guard !Task.isCancelled else {
          return
        }
        let check = HostInternet.check(found, address: self.host.internet.expectedAddress, local: HostInternet.localAddresses)
        if self.lookup?.domain != domain || self.lookup?.check != check {
          withAnimation {
            self.lookup = (domain, check)
          }
        }
        guard check != .pointsHere else {
          return
        }
        wait = .seconds(10)
      }
    }
    .toolbar {
      // While one's used, the way to stop, which keeps it, to use again. In red, and asked first,
      // as links people saved with it may stop working.
      if self.host.configuration.internet.usesName {
        ToolbarItem(placement: .destructiveAction) {
          Button("Stop Using Domain", role: .destructive) {
            self.confirmingStop = true
          }
        }
      }
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          self.dismiss()
        }
      }
      // Saving uses what's set up, so while one's set up but off, that's what it says.
      ToolbarItem(placement: .confirmationAction) {
        Button(self.isOff ? "Use Domain" : "Done") {
          self.save()
        }
        .disabled(self.saving)
      }
    }
    .alert(self.stopTitle, isPresented: self.$confirmingStop) {
      Button("Stop Using Domain", role: .destructive) {
        self.host.stopUsingDomains()
        self.dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Links to your server will use its address instead. Anyone who saved the domain may not reach your server once your address changes.")
    }
  }

  /// What stopping using the domain is confirmed with, naming the one used.
  private var stopTitle: String {
    let internet = self.host.configuration.internet
    guard let domain = internet.ownDomain?.host ?? internet.name?.host else {
      return "Stop using your domain?"
    }
    return "Stop using \(domain)?"
  }

  /// The sheet's title and what a domain's for, over the choice of one, which heads the first
  /// section either way.
  private var header: some View {
    VStack(alignment: .leading, spacing: 16) {
      HostSheetHeader(title: "Domain Name", explanation: "A name is easier to share than your address, and keeps working when your address changes.")
      Picker("Domain", selection: self.$kind) {
        Text("DuckDNS")
          .tag(Kind.duckDNS)
        Text("Custom Domain")
          .tag(Kind.own)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .frame(maxWidth: .infinity)
    }
    .padding(.bottom, 8)
  }

  /// Whether a domain's set up but not used, as it is once it's been stopped.
  private var isOff: Bool {
    let internet = self.host.configuration.internet
    return internet.hasDomain && !internet.usesName
  }

  private struct LookupKey: Equatable {
    var domain: HotlineServerConfiguration.Domain?
    /// The address it's checked against, which may only be found after it's typed.
    var address: String?
  }

  // MARK: DuckDNS

  /// Getting a domain from DuckDNS: the domain added there, and the token it gave, with what to do
  /// there under them.
  private var duckDNSSection: some View {
    Section {
      self.duckDNSFields(nameLabel: "Domain")
    } header: {
      self.header
    } footer: {
      self.duckDNSFooter("A free domain from DuckDNS, which Hotline keeps up to date.")
    }
  }

  /// A DuckDNS domain, typed as the part before ".duckdns.org", and the token DuckDNS gave for it.
  @ViewBuilder
  private func duckDNSFields(nameLabel: String) -> some View {
    LabeledContent(nameLabel) {
      HStack(spacing: 0) {
        TextField(nameLabel, text: self.typing(self.$name, clears: self.$problem), prompt: Text(self.suggestion))
          .labelsHidden()
          .multilineTextAlignment(.trailing)
        Text(".duckdns.org")
          .foregroundStyle(.secondary)
      }
    }
    SecureField("Token", text: self.typing(self.$token, clears: self.$problem), prompt: Text("Paste your token"))
  }

  /// What's wrong with the DuckDNS domain or its token, if anything is, then what the domain's
  /// for, if that needs saying, and what to do at DuckDNS, with the way there.
  private func duckDNSFooter(_ purpose: String?) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if let problem = self.problem {
        Text(problem)
          .foregroundStyle(.red)
      }
      if let purpose {
        Text(purpose)
          .foregroundStyle(.secondary)
      }
      Text("Sign in at [DuckDNS](https://www.duckdns.org), add a domain, and copy your token.")
        .foregroundStyle(.secondary)
    }
    .font(.footnote)
    .fixedSize(horizontal: false, vertical: true)
  }

  // MARK: A Custom Domain

  /// Your own domain, which is one you own or a name your router keeps up to date: where it
  /// points, right under it, and only while that isn't here, Hotline keeping it pointed here,
  /// through DuckDNS, if nothing else is to, then the record that points it here.
  @ViewBuilder
  private var ownDomainSections: some View {
    Section {
      TextField("Domain", text: self.typing(self.$ownDomain, clears: self.$domainProblem), prompt: Text("hotline.example.com"))
        .focused(self.$typingOwnDomain)
      if let domain = self.typedDomain {
        self.status(of: domain)
      }
    } header: {
      self.header
    } footer: {
      // What goes in it, until something does.
      if self.domainProblem != nil || self.typedDomain == nil {
        VStack(alignment: .leading, spacing: 4) {
          if let problem = self.domainProblem {
            Text(problem)
              .foregroundStyle(.red)
          }
          if self.typedDomain == nil {
            Text("A domain you own, or a name your router keeps up to date.")
              .foregroundStyle(.secondary)
          }
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
      }
    }

    // Decided before the record's added, as it's what the record points to.
    if self.offersFollowing {
      Section {
        Toggle("Automatically update if your address changes", isOn: self.$followsWithDuckDNS.animation())
        if self.followsWithDuckDNS {
          self.duckDNSFields(nameLabel: "DuckDNS domain")
        }
      } footer: {
        if self.followsWithDuckDNS {
          self.duckDNSFooter("Hotline keeps a free DuckDNS domain up to date, and yours points to it.")
        }
      }
    }

    if self.showsRecord, let domain = self.typedDomain {
      self.record(for: domain)
    }
  }

  /// Whether Hotline keeping your own domain up to date is offered: while it doesn't point here,
  /// and while Hotline does, or did as the sheet opened, so turning it off doesn't take it away.
  /// Once it points here, there's nothing more to do, unless Hotline's what keeps it here.
  private var offersFollowing: Bool {
    self.needsPointing || self.followsWithDuckDNS || self.followedAtFirst
  }

  /// Whether the record to add is shown: while your own domain doesn't point here, and once
  /// Hotline keeping it up to date is turned on or off, which changes what it has to point to.
  private var showsRecord: Bool {
    self.needsPointing || self.followsWithDuckDNS != self.followedAtFirst
  }

  /// Whether your own domain's been looked up and doesn't point here, as far as can be told, so
  /// how to point it here is shown.
  private var needsPointing: Bool {
    guard let domain = self.typedDomain, let lookup = self.lookup, lookup.domain == domain else {
      return false
    }
    return lookup.check != .pointsHere
  }

  /// Where your own domain points, once it's been looked up, or, for a DuckDNS domain, the way to
  /// DuckDNS's own choice, where Hotline keeps it up to date.
  @ViewBuilder
  private func status(of domain: HotlineServerConfiguration.Domain) -> some View {
    if let label = Self.duckDNSLabel(of: domain) {
      HostDomainStatus(symbol: "info.circle.fill", tint: .blue, title: "This is a DuckDNS domain", detail: "Hotline can keep it up to date for you.") {
        Button("Switch to DuckDNS") {
          self.name = label
          self.kind = .duckDNS
        }
      }
    } else if let lookup = self.lookup, lookup.domain == domain {
      switch lookup.check {
      case .pointsHere:
        HostDomainStatus(symbol: "checkmark.circle.fill", tint: .green, title: "Points to your server")
      case .pointsElsewhere(let addresses):
        HostDomainStatus(symbol: "exclamationmark.triangle.fill", tint: .orange, title: "Points to \(addresses.formatted())", detail: "That isn't your server's address.")
      case .pointsAt(let addresses):
        HostDomainStatus(symbol: "info.circle.fill", tint: .secondary, title: "Points to \(addresses.formatted())")
      case .notFound:
        HostDomainStatus(symbol: "clock.fill", tint: .secondary, title: "No record yet", detail: "New records can take a few minutes to appear.")
      case .failed:
        HostDomainStatus(symbol: "exclamationmark.triangle.fill", tint: .orange, title: "Couldn't check it", detail: "Hotline will try again in a moment.")
      }
    } else {
      HostDomainStatus(symbol: nil, tint: .secondary, title: "Checking…")
    }
  }

  /// The record to add for your own domain, as DNS hosts ask for one: one that points to the
  /// DuckDNS domain, which Hotline keeps up to date, or to the address itself.
  private func record(for domain: HotlineServerConfiguration.Domain) -> some View {
    let value = self.followsWithDuckDNS ? self.typedName?.host : self.host.internet.expectedAddress
    return Section {
      LabeledContent("Type", value: self.followsWithDuckDNS ? "CNAME" : "A")
      LabeledContent("Name") {
        Text(domain.host)
          .lineLimit(1)
          .truncationMode(.middle)
          .textSelection(.enabled)
      }
      LabeledContent("Points to") {
        if let value {
          HStack(spacing: 8) {
            Text(value)
              .lineLimit(1)
              .truncationMode(.middle)
              .textSelection(.enabled)
            HostCopyButton(text: value, help: "Copy \(value)")
          }
        } else {
          Text(self.followsWithDuckDNS ? "Your DuckDNS domain" : "Your address, once your server's on")
            .foregroundStyle(.tertiary)
        }
      }
    } header: {
      Text("Add this record to your domain's DNS")
    } footer: {
      if self.followsWithDuckDNS, domain.isBare {
        HostFootnote("Most DNS hosts only allow this on a subdomain, like hotline.\(domain.host).")
      }
    }
  }

  // MARK: What's Typed

  /// What's typed in a field, which clears what was wrong with it, as typing may put that right.
  /// Only typing does, not filling it in as the sheet opens.
  private func typing(_ text: Binding<String>, clears problem: Binding<String?>) -> Binding<String> {
    Binding {
      text.wrappedValue
    } set: { typed in
      text.wrappedValue = typed
      problem.wrappedValue = nil
    }
  }

  /// A name to give as an example, from the server's own.
  private var suggestion: String {
    HotlineServerConfiguration.Name.suggestion(for: self.host.configuration.name) ?? "myserver"
  }

  /// The DuckDNS domain typed, once it's one.
  private var typedName: HotlineServerConfiguration.Name? {
    HotlineServerConfiguration.Name(self.name)
  }

  /// Your own domain, as it's typed, once it's one, while it's the one chosen.
  private var typedDomain: HotlineServerConfiguration.Domain? {
    self.kind == .own ? HotlineServerConfiguration.Domain(self.ownDomain) : nil
  }

  /// The part of a DuckDNS domain before ".duckdns.org", if it's one, which is better set up as
  /// one, for Hotline to keep up to date.
  private static func duckDNSLabel(of domain: HotlineServerConfiguration.Domain) -> String? {
    guard domain.host.hasSuffix(".duckdns.org") else {
      return nil
    }
    return HotlineServerConfiguration.Name(domain.host)?.label
  }

  /// Uses the domain chosen: a DuckDNS one, once DuckDNS has taken it and its token, which points
  /// it here, or your own, which needn't point here yet, as its record may not have reached
  /// everyone, with a DuckDNS one behind it, if it's to follow your address that way. A DuckDNS
  /// domain left empty isn't used, and nor is anything at all.
  private func save() {
    self.problem = nil
    self.domainProblem = nil
    var own: HotlineServerConfiguration.Domain?
    var usesDuckDNS = true
    if self.kind == .own {
      guard let domain = HotlineServerConfiguration.Domain(self.ownDomain) else {
        self.domainProblem = "Type a domain, like hotline.example.com."
        self.typingOwnDomain = true
        return
      }
      own = domain
      usesDuckDNS = self.followsWithDuckDNS
    }
    var duckDNS: (name: HotlineServerConfiguration.Name, token: String)?
    if usesDuckDNS {
      let typedName = self.name.trimmingCharacters(in: .whitespacesAndNewlines)
      let typedToken = self.token.trimmingCharacters(in: .whitespacesAndNewlines)
      // Empty, with DuckDNS chosen, nothing's used; with your own domain, DuckDNS is needed.
      if !typedName.isEmpty || !typedToken.isEmpty || own != nil {
        guard let name = HotlineServerConfiguration.Name(typedName) else {
          self.problem = typedName.isEmpty ? "Type the domain you added at DuckDNS." : "A DuckDNS domain has only letters, numbers and hyphens."
          return
        }
        guard let token = HotlineServerNameService.token(typedToken) else {
          self.problem = typedToken.isEmpty ? "Paste your DuckDNS token. It's at the top of duckdns.org." : "That doesn't look like a DuckDNS token. Copy it again from duckdns.org."
          return
        }
        duckDNS = (name, token)
      }
    }
    self.saving = true
    Task {
      defer { self.saving = false }
      do {
        try await self.host.useDomains(duckDNS: duckDNS, own: own)
        self.dismiss()
      } catch {
        // DuckDNS turning down the domain or the token, said under them.
        self.problem = error.localizedDescription
      }
    }
  }
}

/// Where your own domain points, as a row: a symbol in its color, or a spinner while it's looked
/// up, what it means, with what to do under that, if anything, and a button at its end, if there's
/// one.
private struct HostDomainStatus<Accessory: View>: View {
  /// The symbol, or nil for a spinner.
  let symbol: String?
  let tint: Color
  let title: String
  var detail: String?
  @ViewBuilder let accessory: () -> Accessory

  var body: some View {
    HStack(alignment: self.detail == nil ? .center : .firstTextBaseline, spacing: 8) {
      Group {
        if let symbol = self.symbol {
          Image(systemName: symbol)
            .foregroundStyle(self.tint)
        } else {
          ProgressView()
            .controlSize(.small)
        }
      }
      .frame(width: 18)
      .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(self.title)
        if let detail = self.detail {
          Text(detail)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      self.accessory()
    }
  }
}

extension HostDomainStatus where Accessory == EmptyView {
  init(symbol: String?, tint: Color, title: String, detail: String? = nil) {
    self.init(symbol: symbol, tint: tint, title: title, detail: detail, accessory: { EmptyView() })
  }
}
#endif
