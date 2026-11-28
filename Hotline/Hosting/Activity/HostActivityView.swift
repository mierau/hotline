#if os(macOS)
import SwiftUI

/// The window your server's activity is in.
struct HostActivityWindow: Scene {
  static let id = "server-activity"

  var body: some Scene {
    Window("Server Activity", id: Self.id) {
      HostActivityView(host: .shared)
        .frame(minWidth: 680, minHeight: 420)
    }
    .defaultSize(width: 880, height: 580)
  }
}

/// Your server's activity, by person: everyone on now, and everyone seen in the days it's kept
/// for, with what each of them did, or what happened on the whole server, and what can be done
/// about them, right there.
struct HostActivityView: View {
  let host: ServerHost

  @State private var model: HostActivityModel
  @State private var search = ""
  @State private var confirmingClear = false

  init(host: ServerHost) {
    self.host = host
    self._model = State(initialValue: HostActivityModel(host: host))
  }

  var body: some View {
    @Bindable var model = self.model
    NavigationSplitView {
      List(selection: $model.scope) {
        Label("Everyone", systemImage: "person.2")
          .tag(HostActivityModel.Scope.everyone)

        let onNow = self.model.onNow.filter { HostActivityModel.matches($0, self.search) }
        if !onNow.isEmpty {
          Section("On Now") {
            ForEach(onNow) { visitor in
              HostVisitorRow(visitor: visitor)
                .tag(HostActivityModel.Scope.visitor(visitor.id))
            }
          }
        }
        let others = self.model.notOnNow.filter { HostActivityModel.matches($0, self.search) }
        if !others.isEmpty {
          Section(self.keptFor) {
            ForEach(others) { visitor in
              HostVisitorRow(visitor: visitor)
                .tag(HostActivityModel.Scope.visitor(visitor.id))
            }
          }
        }
      }
      .listStyle(.sidebar)
      .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
    } detail: {
      HostActivityDetail(host: self.host, model: self.model)
    }
    .searchable(text: self.$search, placement: .sidebar, prompt: "Names, accounts, addresses")
    .navigationTitle("Server Activity")
    .task(id: ReloadKey(scope: self.model.scope, version: self.host.activityVersion)) {
      await self.model.reload()
    }
    .onChange(of: self.host.activityRequest, initial: true) { _, request in
      // Someone, or everyone, asked for from elsewhere, as Settings' list of who's on.
      guard let request else {
        return
      }
      self.host.activityRequest = nil
      self.search = ""
      self.model.scope = request.visitor.map { .visitor($0) } ?? .everyone
    }
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Menu {
          Button("Clear Activity…") {
            self.confirmingClear = true
          }
        } label: {
          Label("More", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .help("More")
      }
    }
    .confirmationDialog("Clear your server's activity?", isPresented: self.$confirmingClear) {
      Button("Clear Activity", role: .destructive) {
        Task { await self.host.clearActivity() }
      }
    } message: {
      Text("Everything it's kept of who's come and gone, and what they've done, is forgotten. This can't be undone.")
    }
  }

  /// What everyone else is listed under: the days activity's kept for.
  private var keptFor: String {
    switch self.host.configuration.activityDays {
    case 0:
      "Not Kept"
    case 1:
      "Last Day"
    case 7:
      "Last Week"
    case 365, 366:
      "Last Year"
    case let days:
      "Last \(days) Days"
    }
  }

  /// What the activity's read again for: who's shown, and anything new written.
  private struct ReloadKey: Equatable {
    let scope: HostActivityModel.Scope
    let version: Int
  }
}

// MARK: - Someone's Activity

/// What happened, on the whole server or to and by someone, with who they are above it.
private struct HostActivityDetail: View {
  let host: ServerHost
  let model: HostActivityModel

  var body: some View {
    VStack(spacing: 0) {
      if let visitor = self.model.shownVisitor {
        HostVisitorHeader(host: self.host, visitor: visitor, people: self.model.people(visitor.id))
      } else {
        HostEveryoneHeader(host: self.host, seen: self.model.visitors.count)
      }
      Divider()
      if let problem = self.model.problem {
        ContentUnavailableView("Activity Unavailable", systemImage: "exclamationmark.triangle", description: Text(problem))
      } else if self.model.entries.isEmpty {
        if self.model.isLoading {
          ProgressView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ContentUnavailableView("Nothing Yet", systemImage: "clock", description: Text("What happens on your server shows here."))
        }
      } else {
        HostTimeline(model: self.model)
      }
    }
  }
}

/// Who's shown, how they've been, and what can be done about them.
private struct HostVisitorHeader: View {
  let host: ServerHost
  let visitor: HotlineServerVisitor
  /// Them, as they're on now, which can be more than once.
  let people: [HotlineServerPerson]

  @State private var messaging = false
  @State private var banning = false

  var body: some View {
    HStack(spacing: 12) {
      HostVisitorIcon(visitor: self.visitor, size: 32)
      VStack(alignment: .leading, spacing: 2) {
        Text(HostActivityText.name(of: self.visitor))
          .font(.title2.weight(.semibold))
          .lineLimit(1)
        Text(HostActivityText.details(of: self.visitor, isOn: !self.people.isEmpty))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer()
      HStack(spacing: 8) {
        if !self.people.isEmpty {
          Button("Message…") {
            self.messaging = true
          }
          Button("Disconnect") {
            Task {
              for person in self.people {
                await self.host.disconnect(person)
              }
            }
          }
        }
        if self.host.isBanned(self.visitor) {
          Button("Lift Ban") {
            Task { await self.host.liftBan(self.visitor) }
          }
        } else if self.visitor.canBeBanned {
          Button("Ban…") {
            self.banning = true
          }
        }
      }
      .fixedSize()
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
    .sheet(isPresented: self.$messaging) {
      HostMessageSheet(name: HostActivityText.name(of: self.visitor)) { text in
        Task {
          for person in self.people {
            await self.host.message(person, text)
          }
        }
      }
    }
    .hostBanSheet(name: HostActivityText.name(of: self.visitor), isPresented: self.$banning, offersThirtyMinutes: self.host.isRunning) { length, reason in
      Task { await self.host.ban(self.visitor, for: length, reason: reason) }
    }
  }
}

/// The whole server's activity: how many have been seen, and whether it's on.
private struct HostEveryoneHeader: View {
  let host: ServerHost
  let seen: Int

  var body: some View {
    HStack(spacing: 12) {
      HostIcon(size: 32, isOn: self.host.isRunning)
      VStack(alignment: .leading, spacing: 2) {
        Text("Everyone")
          .font(.title2.weight(.semibold))
        Text(self.details)
          .foregroundStyle(.secondary)
      }
      Spacer()
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
  }

  private var details: String {
    let seen = self.seen == 1 ? "1 person seen" : "\(self.seen.formatted()) people seen"
    guard self.host.isRunning else {
      return "\(seen) · your server's off"
    }
    let on = self.host.people.count
    return "\(seen) · \(on == 1 ? "1 person" : "\(on.formatted()) people") on now"
  }
}

// MARK: - Timeline

/// What happened, the latest first, by day.
private struct HostTimeline: View {
  let model: HostActivityModel

  var body: some View {
    List {
      ForEach(Self.days(of: self.model.entries), id: \.start) { day in
        Section(Self.title(of: day.start)) {
          ForEach(day.entries) { entry in
            HostActivityRow(entry: entry, line: HostActivityText.line(for: entry, shownFor: self.model.loadedScope?.visitor))
          }
        }
      }
      if self.model.hasEarlier {
        HStack {
          Spacer()
          Button("Show Earlier") {
            Task { await self.model.loadEarlier() }
          }
          Spacer()
        }
        .listRowSeparator(.hidden)
      }
    }
    .listStyle(.inset)
  }

  /// The entries, by the day they started, in the order they're in.
  static func days(of entries: [HotlineServerActivity]) -> [(start: Date, entries: [HotlineServerActivity])] {
    var days: [(start: Date, entries: [HotlineServerActivity])] = []
    let calendar = Calendar.current
    for entry in entries {
      let start = calendar.startOfDay(for: entry.started)
      if days.last?.start == start {
        days[days.count - 1].entries.append(entry)
      } else {
        days.append((start, [entry]))
      }
    }
    return days
  }

  static func title(of day: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(day) {
      return "Today"
    }
    if calendar.isDateInYesterday(day) {
      return "Yesterday"
    }
    let thisYear = calendar.isDate(day, equalTo: .now, toGranularity: .year)
    return thisYear ? day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()) : day.formatted(date: .abbreviated, time: .omitted)
  }
}

/// One thing that happened: when, what, and a little more.
private struct HostActivityRow: View {
  let entry: HotlineServerActivity
  let line: HostActivityLine

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(self.entry.started, format: .dateTime.hour().minute())
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .frame(width: 70, alignment: .trailing)
      Image(systemName: self.line.symbol)
        .foregroundStyle(self.tint)
        .frame(width: 20)
      VStack(alignment: .leading, spacing: 2) {
        Text(self.line.isQuote ? "“\(self.line.title)”" : self.line.title)
          .lineLimit(8)
          .textSelection(.enabled)
        if let subtitle = self.line.subtitle {
          Text(subtitle)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 0)
    }
    .padding(.vertical, 3)
  }

  private var tint: Color {
    switch self.line.tone {
    case .plain:
      .secondary
    case .warning:
      .orange
    case .serious:
      .red
    case .good:
      .green
    }
  }
}

// MARK: - People

/// Someone, as the list of everyone has them: their name, and who they are.
private struct HostVisitorRow: View {
  let visitor: HotlineServerVisitor

  var body: some View {
    HStack(spacing: 8) {
      HostVisitorIcon(visitor: self.visitor, size: 20)
      VStack(alignment: .leading, spacing: 1) {
        Text(HostActivityText.name(of: self.visitor))
          .lineLimit(1)
        Text(HostActivityText.summary(of: self.visitor))
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
    }
  }
}

/// Someone's icon: theirs, this Mac for the host, or a warning for somewhere that was only ever
/// turned away.
private struct HostVisitorIcon: View {
  let visitor: HotlineServerVisitor
  let size: CGFloat

  var body: some View {
    Group {
      if self.visitor.kind == .host {
        Image(systemName: "desktopcomputer")
          .foregroundStyle(.secondary)
      } else if let icon = self.visitor.iconID, self.visitor.visits > 0 {
        Image("Classic/\(icon)")
          .interpolation(.none)
      } else if self.visitor.visits == 0 {
        Image(systemName: "exclamationmark.triangle.fill")
          .symbolRenderingMode(.multicolor)
      } else {
        Image(systemName: "person.crop.circle")
          .foregroundStyle(.secondary)
      }
    }
    .font(.system(size: self.size * 0.8))
    .frame(width: self.size, height: self.size)
  }
}
#endif
