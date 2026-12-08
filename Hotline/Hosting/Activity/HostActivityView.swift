#if os(macOS)
import Charts
import SwiftUI

/// The window your server's activity is in, opened from Settings and the menu bar's server menu,
/// and not listed in the Window menu.
struct HostActivityWindow: Scene {
  static let id = "server-activity"

  var body: some Scene {
    Window("Server Activity", id: Self.id) {
      HostActivityView(host: .shared)
        .frame(minWidth: 680, minHeight: 420)
    }
    .defaultSize(width: 880, height: 580)
    .commandsRemoved()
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
        Label("All Activity", systemImage: "list.bullet.below.rectangle")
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
        HostEveryoneHeader(host: self.host, seen: self.model.seen)
      }
      Divider()
      if let problem = self.model.problem {
        ContentUnavailableView("Activity Unavailable", systemImage: "exclamationmark.triangle", description: Text(problem))
      } else if self.model.entries.isEmpty {
        if self.model.isLoading {
          ProgressView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          VStack(spacing: 0) {
            if self.model.shownVisitor == nil {
              HostActivityChart(host: self.host)
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }
            ContentUnavailableView("Nothing Yet", systemImage: "clock", description: Text("What happens on your server shows here."))
          }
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

/// The whole server's activity: how many have been seen, and how many are connected, or that
/// it's off.
private struct HostEveryoneHeader: View {
  let host: ServerHost
  let seen: Int

  var body: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text("All Activity")
          .font(.title2.weight(.semibold))
        Text(HostActivityText.everyone(seen: self.seen, connected: self.host.isRunning ? self.host.people.count : nil))
          .foregroundStyle(.secondary)
      }
      Spacer()
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 14)
  }
}

// MARK: - Timeline

/// What happened, the latest first, by day, each under a heading of its own, with scans one after
/// another folded into one row, on the whole server's, so whoever really came stands out. Days
/// and rows line up with the header above, with no lines between them, and a row's lit up
/// faintly while the pointer's over it.
private struct HostTimeline: View {
  let model: HostActivityModel

  /// The folded scans shown, by their first entry's id.
  @State private var open: Set<Int64> = []
  /// Who's being banned from a row's menu, kept while the sheet asks how long for.
  @State private var banTarget: HotlineServerVisitor?
  @State private var isBanning = false

  /// How far in everything is: in line with the header above, as the list adds 8 of its own.
  static let inset = EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)

  var body: some View {
    let folding = self.model.loadedScope == .everyone
    List {
      // How busy it's been, over everything, scrolling away with it.
      if folding {
        HostActivityChart(host: self.model.host)
          .padding(.top, 12)
          .padding(.bottom, 4)
          .listRowSeparator(.hidden)
          .listRowInsets(Self.inset)
      }
      ForEach(Self.days(of: self.model.entries), id: \.start) { day in
        Section {
          HostDayHeading(day: day.start)
            .listRowSeparator(.hidden)
            .listRowInsets(Self.inset)
          ForEach(HostActivityModel.rows(of: day.entries, folding: folding, open: self.open)) { row in
            Group {
              switch row {
              case .entry(let entry):
                let visitor = self.visitor(of: entry)
                HostTimelineEntry(
                  entry: entry, line: HostActivityText.line(for: entry, shownFor: self.model.loadedScope?.visitor),
                  visitor: visitor, isBanned: visitor.map(self.model.host.isBanned) ?? false,
                  show: visitor.flatMap { visitor in
                    visitor.id == self.model.loadedScope?.visitor ? nil : { self.model.scope = .visitor(visitor.id) }
                  },
                  ban: {
                    self.banTarget = visitor
                    self.isBanning = true
                  },
                  liftBan: {
                    if let visitor {
                      Task { await self.model.host.liftBan(visitor) }
                    }
                  }
                )
              case .scans(let entries, let isOpen):
                HostScansRow(entries: entries, isOpen: isOpen) {
                  if let first = entries.first?.id {
                    if isOpen {
                      self.open.remove(first)
                    } else {
                      self.open.insert(first)
                    }
                  }
                }
              }
            }
            .listRowSeparator(.hidden)
            .listRowInsets(Self.inset)
          }
        }
        .listSectionSeparator(.hidden)
      }
      if self.model.hasEarlier {
        HStack {
          Spacer()
          Button("Show Earlier") {
            Task { await self.model.loadEarlier() }
          }
          Spacer()
        }
        .padding(.vertical, 8)
        .listRowSeparator(.hidden)
        .listRowInsets(Self.inset)
      }
    }
    .listStyle(.plain)
    .hostBanSheet(name: self.banTarget.map(HostActivityText.name(of:)), isPresented: self.$isBanning, offersThirtyMinutes: self.model.host.isRunning) { length, reason in
      if let visitor = self.banTarget {
        Task { await self.model.host.ban(visitor, for: length, reason: reason) }
      }
    }
  }

  /// Who an entry's about, as everyone's seen them, or as the entry has them, when they're not
  /// among those read, but not you.
  private func visitor(of entry: HotlineServerActivity) -> HotlineServerVisitor? {
    guard let id = entry.visitor, HotlineServerVisitor.kind(of: id) != .host else {
      return nil
    }
    return self.model.visitor(id) ?? HotlineServerVisitor(id: id, name: entry.name, address: entry.address, lastSeen: entry.ended ?? entry.started)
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
}

/// A row lit up, faintly, while the pointer's over it, a little past its edges, with rounded
/// corners, saying when it is, for the row to show what goes with that.
private struct HostHoverHighlight: ViewModifier {
  @Binding var isHovered: Bool

  func body(content: Content) -> some View {
    content
      .contentShape(.rect)
      .background {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .fill(Color.primary.opacity(self.isHovered ? 0.05 : 0))
          .padding(.horizontal, -8)
      }
      .onHover { hovering in
        self.isHovered = hovering
      }
  }
}

/// A day's heading in the timeline: Today or Yesterday, with the date beside it, and for days
/// before, the date itself, with its year when it isn't this one.
private struct HostDayHeading: View {
  let day: Date

  var body: some View {
    let words = HostActivityText.heading(of: self.day)
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(words.title)
        .font(.headline)
      if let date = words.date {
        Text(date)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
    }
    .padding(.top, 14)
    .padding(.bottom, 4)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isHeader)
  }
}

/// One thing that happened: when, what, and a little more.
private struct HostActivityRow: View {
  let entry: HotlineServerActivity
  let line: HostActivityLine

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      // From the left, in line with the day's heading.
      Text(self.entry.started, format: .dateTime.hour().minute())
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .frame(width: 66, alignment: .leading)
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
    .padding(.vertical, 5)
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

/// Scans folded together, as one row: from how many addresses, how many times, and over how long,
/// with the way to show each, in a row of its own, under it.
private struct HostScansRow: View {
  let entries: [HotlineServerActivity]
  let isOpen: Bool
  let toggle: () -> Void

  @State private var isHovered = false

  var body: some View {
    if let latest = self.entries.first {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        HostActivityRow(entry: latest, line: HostActivityText.scans(self.entries))
        Button(self.isOpen ? "Hide" : "Show", action: self.toggle)
          .buttonStyle(.link)
          .help(self.isOpen ? "Hide each one" : "Show each one")
          .accessibilityLabel(self.isOpen ? "Hide scans" : "Show scans")
      }
      .modifier(HostHoverHighlight(isHovered: self.$isHovered))
    }
  }
}

/// Something that happened, as its row in the timeline shows it, lit up faintly while the
/// pointer's over it, with a ••• menu then, and the same on a right click, of what can be done
/// about who it's about: see what else they did, copy where they came from, and ban them, or let
/// them back in. Rows about no one, as your server starting, have none.
private struct HostTimelineEntry: View {
  let entry: HotlineServerActivity
  let line: HostActivityLine
  /// Who it's about, if anyone, but you.
  let visitor: HotlineServerVisitor?
  let isBanned: Bool
  /// Shows what else they did, unless that's what's shown.
  let show: (() -> Void)?
  let ban: () -> Void
  let liftBan: () -> Void

  @State private var isHovered = false
  /// How big the address and ••• are together, for the room the row makes for them.
  @State private var toolsSize: CGSize = .zero

  var body: some View {
    HostActivityRow(entry: self.entry, line: self.line)
      .padding(.trailing, self.visitor == nil ? 0 : 28)
      // A long line fades out under the address while it's shown, rather than running into it.
      .mask {
        HostTrailingCutout(size: self.isHovered && self.address != nil ? self.toolsSize : .zero)
      }
      .overlay(alignment: .trailing) {
        if self.visitor != nil {
          HStack(spacing: 4) {
            if let address = self.address {
              Text(address)
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .opacity(self.isHovered ? 1 : 0)
                .allowsHitTesting(false)
            }
            Menu {
              self.tools
            } label: {
              Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 20)
                .contentShape(.rect)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .foregroundStyle(.secondary)
            .fixedSize()
            // Kept while it's hidden, so a menu that's open stays so as the pointer leaves the row.
            .opacity(self.isHovered ? 1 : 0)
            .help("More")
            .accessibilityLabel("More")
          }
          .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
          } action: { size in
            self.toolsSize = size
          }
        }
      }
      .modifier(HostHoverHighlight(isHovered: self.$isHovered))
      .contextMenu {
        if self.visitor != nil {
          self.tools
        }
      }
  }

  /// Where it came from, shown beside ••• while the pointer's over the row, unless the row says it
  /// already, as for someone known only by their address.
  private var address: String? {
    guard self.visitor != nil, let address = self.entry.address ?? self.visitor?.address, !address.isEmpty else {
      return nil
    }
    if self.line.title.contains(address) || self.line.subtitle?.contains(address) == true {
      return nil
    }
    return address
  }

  @ViewBuilder
  private var tools: some View {
    if let show = self.show {
      Button("Show Activity", action: show)
    }
    if let address = self.visitor?.address {
      Button("Copy Address") {
        ServerHost.copy(address)
      }
    }
    if self.isBanned {
      Divider()
      Button("Lift Ban", action: self.liftBan)
    } else if self.visitor?.canBeBanned == true {
      Divider()
      Button("Ban…", action: self.ban)
    }
  }
}

/// A row's mask while its address is shown: all of it, but for a band at its right, as big as
/// `size` and centered top to bottom, where the address and ••• are, with a little room before
/// them, and faded in from the left. All of it, when `size` is zero.
private struct HostTrailingCutout: View {
  let size: CGSize

  var body: some View {
    VStack(spacing: 0) {
      Rectangle()
      HStack(spacing: 0) {
        Rectangle()
        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
          .frame(width: self.size == .zero ? 0 : 28)
        Color.clear
          .frame(width: self.size == .zero ? 0 : self.size.width + 8)
      }
      .frame(height: self.size.height)
      Rectangle()
    }
  }
}

// MARK: - How Busy It's Been

/// How busy your server's been, over All Activity's timeline, scrolling away with it: the counts
/// the menu bar's panel has, totaled over the last day, week or month, each a tab for its chart,
/// an hour or a day to a bar, which says what it counted while the pointer's on it.
private struct HostActivityChart: View {
  let host: ServerHost

  @SceneStorage("activityChartPeriod") private var period = HostActivityStats.Period.week
  @SceneStorage("activityChartMetric") private var metric = HostActivityStats.Metric.visits
  /// The bars, once they've been read, for the period they were read for.
  @State private var stats: HostActivityStats?
  /// When the bar the pointer's on starts.
  @State private var hovered: Date?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      // The period beside the counts, or over them, when there isn't room for both.
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) {
          self.tabs
          Spacer(minLength: 0)
          self.periodPicker
        }
        VStack(alignment: .leading, spacing: 10) {
          self.periodPicker
          self.tabs
        }
      }
      self.chart
        .frame(height: 128)
    }
    .padding(14)
    .background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 10, style: .continuous))
    .task(id: Reload(period: self.period, version: self.host.activityVersion)) {
      // Again as more's written, and every minute, for what's been counted since.
      while !Task.isCancelled {
        await self.load()
        do {
          try await Task.sleep(for: .seconds(60))
        } catch {
          return
        }
      }
    }
  }

  private var tabs: some View {
    HStack(spacing: 2) {
      ForEach(HostActivityStats.Metric.allCases) { metric in
        HostStatTab(title: metric.title, count: self.stats.map { metric.count(in: $0.total) }, isSelected: metric == self.metric) {
          withAnimation(.snappy) {
            self.metric = metric
          }
        }
      }
    }
    .fixedSize()
  }

  /// The periods, drawn here as a segmented control's segments are, rather than with one: AppKit's,
  /// in a list's row, asks the row for its accessibility as it's updated, which updates the row and
  /// it again, over and over, which hung the app while anything was reading the screen.
  private var periodPicker: some View {
    HStack(spacing: 0) {
      ForEach(HostActivityStats.Period.allCases) { period in
        HostPeriodSegment(title: period.title, isSelected: period == self.period) {
          self.period = period
        }
      }
    }
    .padding(2)
    .background(Color.primary.opacity(0.06), in: .rect(cornerRadius: 7, style: .continuous))
    .fixedSize()
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Period")
  }

  @ViewBuilder
  private var chart: some View {
    let stats = self.stats
    // As the bars were read for, until the next period's are.
    let period = stats?.period ?? self.period
    let metric = self.metric
    let bars = stats?.bars ?? []
    let tallest = bars.map { metric.count(in: $0.counts) }.max() ?? 0
    let scale = HostActivityStats.scale(for: tallest)
    let labeled = Set(Self.labeled(bars, in: period).map(Self.key))
    Chart(bars) { bar in
      let count = metric.count(in: bar.counts)
      // Each bar's a place of its own, by when it starts, so its label's centered under it.
      BarMark(
        x: .value("When", Self.key(of: bar.start)),
        y: .value(metric.title, count),
        width: period == .week ? .fixed(22) : .ratio(0.62)
      )
      // Rounded at the top, and square on the line it stands on.
      .clipShape(UnevenRoundedRectangle(topLeadingRadius: 3, topTrailingRadius: 3, style: .continuous))
      .foregroundStyle(Color.accentColor.opacity(self.hovered == nil || self.hovered == bar.start ? 1 : 0.35))
      .accessibilityLabel(Self.name(of: bar.start, in: period))
      .accessibilityValue(metric.words(count))
      .annotation(position: .top, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
        if self.hovered == bar.start {
          HostChartCallout(count: metric.words(count), when: Self.name(of: bar.start, in: period))
        }
      }
    }
    .chartYScale(domain: 0...scale.top)
    .chartXAxis {
      // Each bar's place has a mark, as places along a chart all do, but only some say what it is.
      AxisMarks(values: bars.map { Self.key(of: $0.start) }) { value in
        if let key = value.as(String.self), labeled.contains(key), let start = Self.start(ofKey: key) {
          AxisValueLabel {
            Text(start, format: Self.label(for: period))
          }
        }
      }
    }
    .chartYAxis {
      AxisMarks(position: .trailing, values: Array(stride(from: 0, through: scale.top, by: scale.step))) { value in
        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
        AxisValueLabel {
          if let count = value.as(Int.self) {
            Text(count.formatted(.number.notation(.compactName)))
          }
        }
      }
    }
    .chartOverlay { proxy in
      GeometryReader { geometry in
        Rectangle()
          .fill(.clear)
          .contentShape(.rect)
          .onContinuousHover { phase in
            switch phase {
            case .active(let location):
              self.hovered = self.bar(at: location, proxy: proxy, geometry: geometry)
            case .ended:
              self.hovered = nil
            }
          }
      }
    }
    .overlay {
      if stats != nil, tallest == 0 {
        Text(metric.nothing(in: period))
          .foregroundStyle(.secondary)
      }
    }
  }

  /// The bar the pointer's on, by when it starts.
  private func bar(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) -> Date? {
    guard let plot = proxy.plotFrame.map({ geometry[$0] }) else {
      return nil
    }
    let x = location.x - plot.minX
    guard x >= 0, x < plot.width, let key: String = proxy.value(atX: x) else {
      return nil
    }
    return Self.start(ofKey: key)
  }

  private func load() async {
    let period = self.period
    guard let since = HostActivityStats.starts(of: period, now: .now).first,
      let hours = try? await self.host.hourlyStatistics(since: since),
      !Task.isCancelled
    else {
      return
    }
    let stats = HostActivityStats(period: period, hours: hours)
    if stats != self.stats {
      self.stats = stats
    }
  }

  /// What a bar's for, as it's said over it: the hour, with its day, or the day.
  static func name(of start: Date, in period: HostActivityStats.Period) -> String {
    period.isHourly
      ? start.formatted(.dateTime.weekday(.abbreviated).hour())
      : start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
  }

  /// How bars are labeled under the chart.
  static func label(for period: HostActivityStats.Period) -> Date.FormatStyle {
    switch period {
    case .day:
      .dateTime.hour()
    case .week:
      .dateTime.weekday(.abbreviated)
    case .month:
      .dateTime.month(.abbreviated).day()
    }
  }

  /// The bars labeled under the chart, by when they start: every sixth hour, each day of a week,
  /// and every seventh day of a month, back from today.
  static func labeled(_ bars: [HostActivityStats.Bar], in period: HostActivityStats.Period, calendar: Calendar = .current) -> [Date] {
    switch period {
    case .day:
      bars.map(\.start).filter { calendar.component(.hour, from: $0) % 6 == 0 }
    case .week:
      bars.map(\.start)
    case .month:
      bars.indices.filter { (bars.count - 1 - $0) % 7 == 0 }.map { bars[$0].start }
    }
  }

  /// A bar's place along the chart, by when it starts, to the second.
  static func key(of start: Date) -> String {
    String(Int64(start.timeIntervalSince1970))
  }

  static func start(ofKey key: String) -> Date? {
    Int64(key).map { Date(timeIntervalSince1970: Double($0)) }
  }

  /// What the bars are read again for: another period, and anything new written.
  private struct Reload: Equatable {
    let period: HostActivityStats.Period
    let version: Int
  }
}

/// One of the counts over the chart, as a tab: what it is, and how many, which its chart's shown
/// for as it's clicked, lit while it is.
private struct HostStatTab: View {
  let title: String
  /// How many, once they've been read.
  let count: Int?
  let isSelected: Bool
  let select: () -> Void

  @State private var isHovered = false

  var body: some View {
    Button(action: self.select) {
      VStack(alignment: .leading, spacing: 1) {
        Text(self.title)
          .font(.subheadline)
          .foregroundStyle(.secondary)
        Text(self.count.map { $0.formatted(.number.notation(.compactName)) } ?? "–")
          .font(.title3.weight(.semibold))
          .foregroundStyle(self.count == nil ? .tertiary : .primary)
      }
      .frame(minWidth: 56, alignment: .leading)
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(Color.primary.opacity(self.isSelected ? 0.08 : self.isHovered ? 0.04 : 0), in: .rect(cornerRadius: 8, style: .continuous))
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .onHover { hovering in
      self.isHovered = hovering
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(self.title)
    .accessibilityValue(self.count.map { $0.formatted() } ?? "")
    .accessibilityAddTraits(self.isSelected ? [.isButton, .isSelected] : .isButton)
  }
}

/// One of the periods over the chart, as a small segmented control's segment: raised while it's
/// chosen.
private struct HostPeriodSegment: View {
  let title: String
  let isSelected: Bool
  let select: () -> Void

  @State private var isHovered = false

  var body: some View {
    Button(action: self.select) {
      Text(self.title)
        .font(.subheadline)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(self.isSelected ? 0.12 : self.isHovered ? 0.05 : 0), in: .rect(cornerRadius: 5, style: .continuous))
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .onHover { hovering in
      self.isHovered = hovering
    }
    .accessibilityAddTraits(self.isSelected ? [.isButton, .isSelected] : .isButton)
  }
}

/// What a bar counted, over it while the pointer's on it: how many, and when.
private struct HostChartCallout: View {
  let count: String
  let when: String

  var body: some View {
    HStack(spacing: 5) {
      Text(self.count)
        .fontWeight(.semibold)
      Text(self.when)
        .foregroundStyle(.secondary)
    }
    .font(.callout)
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(.background, in: .rect(cornerRadius: 6, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
    }
    .shadow(color: .black.opacity(0.1), radius: 2, y: 1)
    .fixedSize()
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
