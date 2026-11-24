#if os(macOS)
import SwiftUI

// MARK: - Summaries

/// The address people on the internet reach the server at, or will, as its row's title, which can
/// be selected to copy: its domain, once that points here, or its address, or, until there is one,
/// what the row's about.
struct HostInternetAddress: View {
  let host: ServerHost

  var body: some View {
    if let address = self.host.internetAddress {
      Text(address)
        .textSelection(.enabled)
    } else {
      Text("Internet address")
    }
  }
}

/// How letting people on the internet connect is going, under its address.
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
      } else if internet.ahead?.address != nil {
        Text("Your server will be accessible on the internet at this address once started.")
      } else {
        Text("Your server will be accessible on the internet once started.")
      }
    case .opening:
      Text(self.host.configuration.internet.forwardedByHand ? "Finding your address…" : "Asking your router…")
    case .open:
      Text("Your server is accessible on the internet at this address.")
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

/// The domain name people connect with, and how pointing it at the server is going, under its
/// switch.
struct HostNameSummary: View {
  let host: ServerHost

  var body: some View {
    let settings = self.host.configuration.internet
    let internet = self.host.internet
    if settings.usesName, settings.hasDomain {
      if case .failed(let reason) = internet.nameStatus {
        Text(reason)
          .foregroundStyle(.orange)
      } else if let domain = settings.ownDomain {
        switch internet.domainStatus {
        case .checking:
          Text("Checking \(domain.host)…")
        case .checked(.pointsElsewhere), .checked(.notFound):
          Text("\(domain.host) doesn't point to your server yet.")
            .foregroundStyle(.orange)
        default:
          Text(domain.host)
        }
      } else if let name = settings.name {
        if case .updating = internet.nameStatus {
          Text("Updating \(name.host)…")
        } else {
          Text(name.host)
        }
      }
    } else {
      Text("Links and bookmarks keep working when your address changes.")
    }
  }
}

// MARK: - Internet

/// Letting people on the internet connect, in detail: what's open, where, and what to do when the
/// router can't let them through by itself, which includes saying it's been done by hand.
struct HostInternetSheet: View {
  let host: ServerHost

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    Form {
      Section {
        HStack(alignment: self.explanation == nil ? .center : .top, spacing: 12) {
          Image(systemName: self.symbol)
            .font(.title)
            .foregroundStyle(self.tint)
            .frame(width: 32)
          VStack(alignment: .leading, spacing: 4) {
            Text(self.headline)
              .font(.headline)
            if let explanation = self.explanation {
              Text(explanation)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
        .padding(.vertical, 4)
      }

      Section {
        if let address = self.host.internet.expectedAddress {
          LabeledContent("Your address", value: address)
        }
        if let local = HostInternet.localAddress {
          LabeledContent("This Mac", value: local)
        }
        LabeledContent("Ports", value: HostInternetText.ports(for: self.host.configuration))
      } footer: {
        HostFootnote("People who connect can see your home's address, as with any server.")
      }

      if self.offersForwarding {
        Section {
          Toggle("I forwarded the ports myself", isOn: self.host.binding(\.internet.forwardedByHand))
        }
      }
    }
    .formStyle(.grouped)
    .frame(width: 480, height: 460)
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

  /// What the router said, before the server's on, would stop people reaching it once it is.
  private var problemAhead: HotlineServerPortMapper.Failure? {
    self.host.configuration.internet.isOn && self.host.internet.status == .off ? self.host.internet.ahead?.problem : nil
  }

  private var byHand: Bool {
    self.host.configuration.internet.forwardedByHand
  }

  /// Whether the ports can be said to be forwarded by hand: when they are, or when the router
  /// couldn't open them, unless that's because the provider shares the address, which no
  /// forwarding gets past.
  private var offersForwarding: Bool {
    if self.byHand {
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
      self.host.configuration.internet.isOn ? "Opens when your server's on" : "Only your network can connect"
    case .opening:
      self.byHand ? "Finding your address…" : "Asking your router…"
    case .open:
      // Ports forwarded by hand can't be checked from here, so it isn't said they work.
      self.byHand ? "Hotline can't check ports you forward" : "People anywhere can connect"
    case .failed(let failure, _):
      HostInternetText.summary(of: failure)
    }
  }

  /// A word more under the headline, only where it says what to do, or what's done for you.
  private var explanation: String? {
    if let problem = self.problemAhead {
      return HostInternetText.help(for: problem)
    }
    switch self.host.internet.status {
    case .off:
      if self.byHand {
        return nil
      }
      return self.host.configuration.internet.isOn
        ? "Hotline asks your router to let people in."
        : "Turn this on, and Hotline asks your router to let people in while your server's on."
    case .opening:
      return nil
    case .open:
      return self.byHand ? "Ask someone outside your network to try your link." : nil
    case .failed(let failure, _):
      return HostInternetText.help(for: failure)
    }
  }
}

/// What the Internet details say, by what came of asking the router.
enum HostInternetText {
  static func summary(of failure: HotlineServerPortMapper.Failure) -> String {
    switch failure {
    case .unsupported:
      "Your router didn't open the ports"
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

  /// What to do about it. The ports, and this Mac's address, are listed below it.
  static func help(for failure: HotlineServerPortMapper.Failure) -> String {
    switch failure {
    case .unsupported, .noAnswer:
      "Turn on UPnP or NAT-PMP in your router's settings, or forward the ports below to this Mac."
    case .doubleNAT:
      "Put your provider's modem in bridge mode, or forward the ports below on both routers."
    case .sharedAddress:
      "People outside can't reach a shared address. Your provider may give you one of your own if you ask."
    case .portsMoved:
      "Hotline apps can't use them. Choose other ports in Advanced…, or forward the ports below to this Mac."
    case .other(let code):
      "Forward the ports below to this Mac yourself. (Error \(code))"
    }
  }

  /// The ports to open, as "TCP 5600 and 5601, and 5500 and 5501 for classic Hotline".
  static func ports(for configuration: HotlineServerConfiguration) -> String {
    let secure = configuration.encryption.port
    var text = "TCP \(secure) and \(secure &+ 1)"
    if configuration.allowsOlderApps {
      text += ", and \(configuration.port) and \(configuration.port &+ 1) for classic Hotline"
    }
    return text
  }
}

// MARK: - A Domain Name

/// Choosing the domain name people connect with, which stays the same when the server's address
/// changes: a free one from DuckDNS, which Hotline keeps pointed at the server, or one of the
/// host's own, which they point here with a record Hotline gives them, and checks. Their own can
/// follow the server's address by pointing at a DuckDNS one, which Hotline keeps pointed here.
struct HostNameSheet: View {
  let host: ServerHost

  /// Which domain people connect with.
  enum Kind: Hashable {
    case duckDNS
    case own
  }

  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var kind: Kind
  @State private var name = ""
  @State private var token = ""
  @State private var ownDomain = ""
  /// Whether your own domain follows the server's address by pointing at a DuckDNS domain.
  @State private var followsWithDuckDNS = true
  @FocusState private var typingOwnDomain: Bool
  @State private var saving = false
  @State private var problem: String?
  /// Where the domain typed as your own points, once it's been looked up.
  @State private var lookup: (domain: HotlineServerConfiguration.Domain, check: HostInternet.DomainCheck)?
  /// Goes up to look it up again.
  @State private var lookups = 0

  init(host: ServerHost) {
    self.host = host
    // The one in use, from the start, so it's never seen to change as the sheet opens.
    self._kind = State(initialValue: host.configuration.internet.ownDomain == nil ? .duckDNS : .own)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HostSheetHeader(title: "Domain Name", explanation: "A name is easier to share than your address, and keeps working when your address changes.")

      Picker("Domain", selection: self.$kind) {
        Text("Free from DuckDNS")
          .tag(Kind.duckDNS)
        Text("Your Own Domain")
          .tag(Kind.own)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .frame(maxWidth: .infinity)

      switch self.kind {
      case .duckDNS:
        self.duckDNSSection
      case .own:
        self.ownDomainSection
      }

      if let problem = self.problem {
        Text(problem)
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(20)
    .frame(width: 440)
    .onAppear {
      let internet = self.host.configuration.internet
      self.name = internet.name?.label ?? ""
      self.token = internet.name == nil ? "" : self.host.folder.loadNameToken() ?? ""
      self.ownDomain = internet.ownDomain?.host ?? ""
      self.followsWithDuckDNS = internet.ownDomain == nil || internet.name != nil
      // What's wrong with DuckDNS now, to put right here.
      if case .failed(let reason) = self.host.internet.nameStatus {
        self.problem = reason
      }
    }
    .onChange(of: self.kind) { _, kind in
      self.problem = nil
      // Chosen, your own domain's typed in next, once its field's there.
      if kind == .own, self.ownDomain.isEmpty {
        Task {
          self.typingOwnDomain = true
        }
      }
    }
    // Looked up as it's typed, once typing pauses.
    .task(id: HostLookAhead(host: self.host)) {
      await HostLookAhead.ask(self.host)
    }
    .task(id: LookupKey(domain: self.typedDomain, attempt: self.lookups, address: self.host.internet.expectedAddress)) {
      guard let domain = self.typedDomain else {
        self.lookup = nil
        return
      }
      if self.lookup?.domain != domain {
        self.lookup = nil
      }
      do {
        try await Task.sleep(for: .milliseconds(500))
      } catch {
        return
      }
      let lookUp = self.host.internet.lookUp
      let found = await lookUp(domain.host)
      guard !Task.isCancelled else {
        return
      }
      self.lookup = (domain, HostInternet.check(found, address: self.host.internet.expectedAddress, local: HostInternet.localAddresses))
    }
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          self.dismiss()
        }
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Done") {
          self.save()
        }
        .disabled(self.saving)
      }
    }
  }

  private struct LookupKey: Equatable {
    var domain: HotlineServerConfiguration.Domain?
    var attempt: Int
    /// The address it's checked against, which may only be found after it's typed.
    var address: String?
  }

  // MARK: DuckDNS

  /// Getting a domain from DuckDNS: what to do there, and what to bring back.
  private var duckDNSSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      self.duckDNSInstructions
      self.duckDNSFields(nameLabel: "Domain")
    }
  }

  /// What to do at DuckDNS, beside the way there.
  private var duckDNSInstructions: some View {
    HStack(alignment: .firstTextBaseline) {
      Self.note("Sign in at DuckDNS, add a domain, and copy your token.")
      Spacer(minLength: 8)
      Button {
        if let url = URL(string: "https://www.duckdns.org") {
          self.openURL(url)
        }
      } label: {
        Label("Open DuckDNS", systemImage: "arrow.up.right")
      }
      .controlSize(.small)
      .help("Open duckdns.org in your browser")
    }
  }

  /// A DuckDNS domain, and the token DuckDNS gave for it.
  private func duckDNSFields(nameLabel: String) -> some View {
    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 10) {
      GridRow {
        Text(nameLabel)
          .gridColumnAlignment(.trailing)
        HStack(spacing: 4) {
          TextField(nameLabel, text: self.$name, prompt: Text(self.suggestion))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
          Text(".duckdns.org")
            .foregroundStyle(.secondary)
        }
      }
      GridRow {
        Text("Token")
        SecureField("Token", text: self.$token, prompt: Text("Paste your token"))
          .labelsHidden()
          .textFieldStyle(.roundedBorder)
      }
    }
  }

  // MARK: Your Own Domain

  /// Your own domain: whether Hotline keeps it up to date, through DuckDNS, the record to add to
  /// it, and where it points now.
  private var ownDomainSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text("Domain")
        TextField("Domain", text: self.$ownDomain, prompt: Text("hotline.example.com"))
          .labelsHidden()
          .textFieldStyle(.roundedBorder)
          .focused(self.$typingOwnDomain)
      }

      if self.typedDomain?.host.hasSuffix(".duckdns.org") == true {
        Self.note("That's a DuckDNS domain. Choose Free from DuckDNS instead.")
      } else {
        VStack(alignment: .leading, spacing: 10) {
          Toggle("Update automatically when your address changes", isOn: self.$followsWithDuckDNS)
            .toggleStyle(.checkbox)
          if self.followsWithDuckDNS {
            VStack(alignment: .leading, spacing: 10) {
              self.duckDNSInstructions
              self.duckDNSFields(nameLabel: "DuckDNS")
            }
            .padding(.leading, 20)
          }
        }

        self.record
      }

      self.lookupStatus
    }
  }

  /// The record to add for your own domain: one that points to the DuckDNS domain, which Hotline
  /// keeps up to date, or to the address itself.
  @ViewBuilder
  private var record: some View {
    let domain = self.typedDomain
    VStack(alignment: .leading, spacing: 8) {
      Self.note("Add this record to your domain's DNS settings:")
      if self.followsWithDuckDNS {
        HostDNSRecord(type: "CNAME", name: domain?.host, value: self.typedName?.host, unknownValue: "Your DuckDNS domain")
        if let domain, domain.isBare {
          Self.note("Most DNS hosts only allow this on a subdomain, like hotline.\(domain.host).")
        }
      } else {
        HostDNSRecord(type: "A", name: domain?.host, value: self.host.internet.expectedAddress, unknownValue: "Your address, once your server's on")
      }
    }
  }

  /// Where your own domain points, as it's typed, once it's been looked up.
  @ViewBuilder
  private var lookupStatus: some View {
    if let domain = self.typedDomain {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        if let lookup = self.lookup, lookup.domain == domain {
          switch lookup.check {
          case .pointsHere:
            Image(systemName: "checkmark.circle.fill")
              .foregroundStyle(.green)
            Text("It points to your server.")
          case .pointsElsewhere(let addresses):
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
            Text("It points to \(addresses.formatted()), not your server.")
          case .pointsAt(let addresses):
            Image(systemName: "info.circle")
              .foregroundStyle(.secondary)
            Text("It points to \(addresses.formatted()).")
          case .notFound:
            Image(systemName: "clock")
              .foregroundStyle(.secondary)
            Text("No record yet. New records can take a few minutes to appear.")
          case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(.orange)
            Text("It couldn't be checked.")
          }
          if lookup.check != .pointsHere {
            Spacer(minLength: 4)
            Button("Check Again") {
              self.lookup = nil
              self.lookups += 1
            }
            .controlSize(.small)
          }
        } else {
          ProgressView()
            .controlSize(.small)
          Text("Checking…")
        }
      }
      .font(.callout)
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  private static func note(_ text: String) -> some View {
    Text(text)
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  // MARK: What's Typed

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

  /// Uses the domain chosen: a DuckDNS one, once DuckDNS has taken it and its token, which points
  /// it here, or your own, which needn't point here yet, as its record may not have reached
  /// everyone, with a DuckDNS one behind it, if it's to follow your address that way. A DuckDNS
  /// domain left empty isn't used, and nor is anything at all.
  private func save() {
    self.problem = nil
    var own: HotlineServerConfiguration.Domain?
    var usesDuckDNS = true
    if self.kind == .own {
      guard let domain = HotlineServerConfiguration.Domain(self.ownDomain) else {
        self.problem = "Type a domain, like hotline.example.com."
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
        try await self.host.setDomains(duckDNS: duckDNS, own: own)
        self.dismiss()
      } catch {
        self.problem = error.localizedDescription
      }
    }
  }
}

/// A DNS record to add, laid out as DNS hosts' settings ask for one, with what it points to, to
/// copy.
private struct HostDNSRecord: View {
  let type: String
  /// The domain it's for, or nil, until one's typed.
  let name: String?
  /// What it points to, or nil, while that isn't known, which `unknownValue` describes.
  let value: String?
  let unknownValue: String

  var body: some View {
    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
      GridRow {
        Text("Type")
          .foregroundStyle(.secondary)
          .gridColumnAlignment(.trailing)
        Text(self.type)
          .monospaced()
      }
      GridRow {
        Text("Name")
          .foregroundStyle(.secondary)
        Group {
          if let name = self.name {
            Text(name)
              .textSelection(.enabled)
          } else {
            Text("hotline.example.com")
              .foregroundStyle(.tertiary)
          }
        }
        .monospaced()
        .lineLimit(1)
        .truncationMode(.middle)
      }
      GridRow {
        Text("Points to")
          .foregroundStyle(.secondary)
        if let value = self.value {
          HStack(spacing: 6) {
            Text(value)
              .monospaced()
              .lineLimit(1)
              .truncationMode(.middle)
              .textSelection(.enabled)
            Button {
              ServerHost.copy(value)
            } label: {
              Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Copy \(value)")
            .accessibilityLabel("Copy \(value)")
          }
        } else {
          Text(self.unknownValue)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .font(.callout)
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
  }
}
#endif
