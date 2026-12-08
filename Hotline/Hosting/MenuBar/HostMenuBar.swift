#if os(macOS)
import SwiftUI

/// Your server in the menu bar, when you'd like it there: whether it's on, how busy it is now and
/// has been lately, who's on, and what you do most, without opening Settings. What takes more,
/// like disconnecting or banning someone, is in the Activity window, a click away.
struct HostMenuBarExtra: Scene {
  var host: ServerHost = .shared

  var body: some Scene {
    MenuBarExtra(isInserted: Binding { self.host.showsMenuBarItem } set: { self.host.showMenuBarItem($0) }) {
      HostMenuBarPanel(host: self.host)
    } label: {
      HostMenuBarLabel(host: self.host)
    }
    .menuBarExtraStyle(.window)
  }
}

/// The server in the menu bar: its icon, with how many are on, while anyone is.
private struct HostMenuBarLabel: View {
  let host: ServerHost

  var body: some View {
    let count = self.host.isRunning ? self.host.people.count : 0
    Group {
      if count > 0 {
        Label {
          Text("\(count)")
        } icon: {
          Image("Menu Bar Extra")
        }
        .labelStyle(.titleAndIcon)
      } else {
        Image("Menu Bar Extra")
      }
    }
    .accessibilityLabel(self.host.isRunning ? "Hotline Server, \(self.host.statusText)" : "Hotline Server, offline")
  }
}

/// What the menu bar shows of the server, as Control Center shows what it controls.
struct HostMenuBarPanel: View {
  let host: ServerHost

  @Environment(\.openWindow) private var openWindow
  /// How busy it is now, while it's on, and has been the past day, read every second while the
  /// panel's open.
  @State private var live: HotlineServerLiveStatistics?
  @State private var pastDay: HotlineServerStatistics?
  /// Who a message is to: someone on, or nil for everyone.
  @State private var recipient: HotlineServerPerson.ID?
  @FocusState private var writing: Bool

  /// How many people are listed, before the rest are left to the Activity window.
  private static let peopleShown = 6

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      self.header
        .padding(12)

      if self.host.isRunning, let link = self.host.link {
        Divider()
        HStack {
          Text(link)
            .font(.callout.monospaced())
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
          Spacer()
          Button("Copy") {
            ServerHost.copy(link)
          }
          .controlSize(.small)
          .help("Copy the link people connect with")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
      }

      Divider()
      VStack(alignment: .leading, spacing: 10) {
        if self.host.isRunning {
          HostStatRow(title: "Now", stats: Self.now(self.live ?? HotlineServerLiveStatistics(people: self.host.people.count)))
        }
        HostStatRow(title: "Past 24 Hours", stats: Self.pastDay(self.pastDay ?? HotlineServerStatistics()))
      }
      .padding(12)

      Divider()
      self.people
        .padding(.vertical, 8)

      if self.host.isRunning {
        Divider()
        HostMessageField(host: self.host, recipient: self.$recipient, writing: self.$writing)
          .padding(12)
      }

      Divider()
      HStack(spacing: 8) {
        Button("Activity…") {
          self.host.requestActivity(of: nil)
          self.open(HostActivityWindow.id)
        }
        Button("Connect as Admin") {
          Task {
            if let server = await self.host.adminServer() {
              NSApp.activate()
              self.openWindow(id: "server", value: server)
            }
          }
        }
        .disabled(!self.host.isRunning)
        Spacer()
        Button("Settings…") {
          self.host.requestSettings()
          self.open("settings")
        }
      }
      .controlSize(.small)
      .padding(12)
    }
    .frame(width: 320)
    .task {
      // While the panel's open, and only then.
      while !Task.isCancelled {
        self.live = await self.host.liveStatistics()
        self.pastDay = try? await self.host.statistics(since: .now.addingTimeInterval(-86_400))
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  // MARK: - Parts

  private var header: some View {
    HStack(spacing: 10) {
      Image("Server Large")
      VStack(alignment: .leading, spacing: 1) {
        Text("Hotline Server")
          .font(.headline)
        if let started = self.host.startedAt {
          TimelineView(.periodic(from: started, by: 60)) { context in
            Text(HostActivityText.uptime(since: started, at: context.date).map { "Online for \($0)" } ?? "Online")
              .font(.callout)
              .foregroundStyle(.secondary)
          }
        } else {
          Text(self.host.statusText)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
      Spacer()
      Toggle("Hotline Server", isOn: Binding {
        self.host.state == .running || self.host.state == .starting
      } set: { on in
        if on {
          Task { await self.host.start() }
        } else if let message = self.askStopping() {
          Task { await self.host.stop(message: message) }
        }
      })
      .labelsHidden()
      .toggleStyle(.switch)
      .disabled(self.host.state == .starting || self.host.state == .stopping)
    }
  }

  @ViewBuilder
  private var people: some View {
    let people = self.host.people
    VStack(alignment: .leading, spacing: 2) {
      HostMenuBarHeading("People")
      if people.isEmpty {
        Text(self.host.isRunning ? "No one's connected." : "Start your server to let people connect.")
          .foregroundStyle(.secondary)
          .padding(.horizontal, 12)
          .padding(.vertical, 4)
      }
      ForEach(people.prefix(Self.peopleShown)) { person in
        Button {
          self.host.requestActivity(of: person.visitor)
          self.open(HostActivityWindow.id)
        } label: {
          HostPersonRow(person: person)
            .contentShape(.rect)
        }
        .buttonStyle(HostMenuBarRowStyle())
        .help("Show \(person.name)'s Activity")
        .contextMenu {
          Button("Send Message") {
            self.recipient = person.id
            self.writing = true
          }
          Button("Show Activity") {
            self.host.requestActivity(of: person.visitor)
            self.open(HostActivityWindow.id)
          }
        }
      }
      if people.count > Self.peopleShown {
        Button("And \(people.count - Self.peopleShown) More…") {
          self.host.requestActivity(of: nil)
          self.open(HostActivityWindow.id)
        }
        .buttonStyle(.link)
        .padding(.horizontal, 12)
        .padding(.top, 2)
      }
    }
  }

  /// What's going on now, as the panel shows it.
  static func now(_ live: HotlineServerLiveStatistics) -> [HostStat] {
    [
      HostStat(value: live.people.formatted(), label: live.people == 1 ? "Person" : "People"),
      HostStat(value: live.transfers.formatted(), label: live.transfers == 1 ? "Transfer" : "Transfers"),
      HostStat(value: Self.speed(live.sending), label: "Sending"),
      HostStat(value: Self.speed(live.receiving), label: "Receiving"),
    ]
  }

  /// How busy it's been the past day, as the panel shows it.
  static func pastDay(_ stats: HotlineServerStatistics) -> [HostStat] {
    [
      HostStat(value: Self.count(stats.visits), label: stats.visits == 1 ? "Visit" : "Visits"),
      HostStat(value: Self.count(stats.chatMessages), label: "Chat"),
      HostStat(value: Self.count(stats.downloads), label: stats.downloads == 1 ? "Download" : "Downloads"),
      HostStat(value: Self.count(stats.uploads), label: stats.uploads == 1 ? "Upload" : "Uploads"),
    ]
  }

  /// A count, short, as "1.2K" past a thousand.
  static func count(_ count: Int) -> String {
    count.formatted(.number.notation(.compactName))
  }

  /// A speed, in bytes a second, as "1.5 MB/s", in kilobytes or more, as a quiet server's speed
  /// reads best as "0 KB/s", with a tenth under ten.
  static func speed(_ bytesPerSecond: Double) -> String {
    let units = ["KB", "MB", "GB"]
    var value = max(0, bytesPerSecond) / 1_000
    var unit = 0
    while value >= 1_000, unit < units.count - 1 {
      value /= 1_000
      unit += 1
    }
    let digits = value > 0 && value < 10 ? 1 : 0
    return "\(value.formatted(.number.precision(.fractionLength(0...digits)))) \(units[unit])/s"
  }

  // MARK: - Doing

  /// Opens one of Hotline's windows, in front, as the menu bar's panel goes.
  private func open(_ id: String) {
    NSApp.activate()
    self.openWindow(id: id)
  }

  /// Asks first, when there are people on, and what to tell them, giving back what they're told,
  /// or nil when it's cancelled. With nobody on, it's the usual words, and nothing's asked.
  private func askStopping() -> String? {
    let count = self.host.people.count
    guard count > 0 else {
      return HotlineServer.defaultStopMessage
    }
    NSApp.activate()
    let alert = NSAlert()
    alert.messageText = "Stop your server?"
    alert.informativeText = count == 1 ? "1 person will be disconnected and shown this message." : "\(count) people will be disconnected and shown this message."
    let field = HostStopMessage.field()
    alert.accessoryView = field
    // Red, as in Settings, as it ends everyone's visit.
    alert.addButton(withTitle: "Stop Server").hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
  }
}

/// The field for what everyone on your server is told as it stops, under an alert's text,
/// filled in with the usual words to change.
enum HostStopMessage {
  static func field() -> NSTextField {
    let field = NSTextField(string: HotlineServer.defaultStopMessage)
    field.placeholderString = "Message to everyone"
    field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
    return field
  }
}

/// A number, and what it's of, as the panel's rows of them show it.
struct HostStat: Equatable {
  let value: String
  let label: String
}

/// A row of numbers under a heading, as Control Center shows them.
private struct HostStatRow: View {
  let title: String
  let stats: [HostStat]

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(self.title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
      HStack(spacing: 0) {
        ForEach(self.stats, id: \.label) { stat in
          VStack(spacing: 1) {
            Text(stat.value)
              .font(.title3.weight(.semibold))
              .monospacedDigit()
              .lineLimit(1)
              .minimumScaleFactor(0.6)
            Text(stat.label)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          .frame(maxWidth: .infinity)
          .accessibilityElement(children: .combine)
        }
      }
      .padding(.vertical, 8)
      .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 10))
    }
  }
}

/// A message from the server, typed and sent from the menu bar: to everyone on, or to one of them,
/// as the menu above it says, without connecting as admin.
private struct HostMessageField: View {
  let host: ServerHost
  @Binding var recipient: HotlineServerPerson.ID?
  var writing: FocusState<Bool>.Binding

  @State private var text = ""
  /// Who the last one went to, said in the field until it's written in again.
  @State private var sentTo: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Menu {
        Button("Everyone") {
          self.recipient = nil
        }
        if !self.host.people.isEmpty {
          Divider()
        }
        ForEach(self.host.people) { person in
          Button(person.name) {
            self.recipient = person.id
          }
        }
      } label: {
        Text("To \(self.person?.name ?? "Everyone")")
      }
      .menuStyle(.borderlessButton)
      .controlSize(.small)
      .fixedSize()
      .help("Who It's To")

      HStack(spacing: 6) {
        TextField("Message", text: self.$text, prompt: Text(self.prompt))
          .textFieldStyle(.roundedBorder)
          .labelsHidden()
          .focused(self.writing)
          .onSubmit(self.send)
          .onChange(of: self.text) {
            self.sentTo = nil
          }
        Button(action: self.send) {
          Image(systemName: "paperplane")
        }
        .disabled(self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .help(self.person.map { "Send to \($0.name)" } ?? "Send to Everyone")
      }
    }
    // Someone who's left can't be sent to: it's back to everyone.
    .onChange(of: self.host.people) {
      if self.recipient != nil, self.person == nil {
        self.recipient = nil
      }
    }
  }

  /// Who it's to, while they're on.
  private var person: HotlineServerPerson? {
    self.recipient.flatMap { id in self.host.people.first { $0.id == id } }
  }

  private var prompt: String {
    if let sentTo = self.sentTo {
      return "Sent to \(sentTo)"
    }
    return self.person.map { "Message \($0.name)" } ?? "Message everyone"
  }

  private func send() {
    let text = self.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
      return
    }
    let person = self.person
    self.text = ""
    Task {
      if let person {
        await self.host.message(person, text)
      } else {
        await self.host.broadcast(text)
      }
      self.sentTo = person?.name ?? "everyone"
    }
  }
}

/// A heading in the menu bar's panel, as Control Center's are.
private struct HostMenuBarHeading: View {
  let title: String

  init(_ title: String) {
    self.title = title
  }

  var body: some View {
    Text(self.title)
      .font(.caption.weight(.semibold))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 12)
      .padding(.bottom, 2)
  }
}

/// A row in the menu bar's panel that highlights as the pointer's over it, as menu items do.
private struct HostMenuBarRowStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    HostMenuBarRow(configuration: configuration)
  }

  private struct HostMenuBarRow: View {
    let configuration: ButtonStyleConfiguration
    @State private var hovering = false

    var body: some View {
      self.configuration.label
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
          RoundedRectangle(cornerRadius: 6)
            .fill(self.hovering || self.configuration.isPressed ? Color.primary.opacity(0.08) : .clear)
        )
        .padding(.horizontal, 4)
        .onHover { self.hovering = $0 }
    }
  }
}
#endif
