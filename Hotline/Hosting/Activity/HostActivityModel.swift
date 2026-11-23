#if os(macOS)
import Foundation
import Observation

/// What the Activity window shows: everyone seen in the days activity's kept for, and what
/// happened, on the whole server or to and by one of them, the latest first, read a page at a
/// time, and read again as more happens.
@MainActor @Observable
final class HostActivityModel {
  /// Whose activity is shown.
  enum Scope: Hashable {
    case everyone
    case visitor(HotlineServerVisitor.ID)

    var visitor: HotlineServerVisitor.ID? {
      if case .visitor(let id) = self {
        return id
      }
      return nil
    }
  }

  let host: ServerHost

  /// Whose activity is shown, which `reload()` reads.
  var scope: Scope = .everyone
  private(set) var visitors: [HotlineServerVisitor] = []
  /// What happened, as read for `loadedScope`.
  private(set) var entries: [HotlineServerActivity] = []
  private(set) var loadedScope: Scope?
  /// Whether there's more, earlier, than what's been read.
  private(set) var hasEarlier = false
  private(set) var isLoading = false
  private(set) var problem: String?

  /// Reads that have started, so one that finishes after a later one doesn't replace what it read.
  @ObservationIgnored private var reads = 0

  /// How many entries are read at a time.
  static let page = 200

  init(host: ServerHost) {
    self.host = host
  }

  /// Reads everyone, and what happened in the scope, again: as much as was read before, if it's
  /// the same scope, or from the latest, if it's another.
  func reload() async {
    self.reads += 1
    let read = self.reads
    let scope = self.scope
    if scope != self.loadedScope {
      self.entries = []
      self.hasEarlier = false
    }
    let limit = max(Self.page, self.entries.count)
    self.isLoading = true
    defer {
      if read == self.reads {
        self.isLoading = false
      }
    }
    do {
      let visitors = try await self.host.visitors()
      let entries = try await self.host.activity(of: scope.visitor, limit: limit + 1)
      guard read == self.reads else {
        return
      }
      self.visitors = visitors
      self.entries = Array(entries.prefix(limit))
      self.loadedScope = scope
      self.hasEarlier = entries.count > limit
      self.problem = nil
    } catch {
      guard read == self.reads else {
        return
      }
      self.problem = "Your server's activity couldn't be read: \(error.localizedDescription)"
    }
  }

  /// Reads another page, of what came before what's been read.
  func loadEarlier() async {
    guard self.hasEarlier, let last = self.entries.last, let scope = self.loadedScope else {
      return
    }
    self.reads += 1
    let read = self.reads
    do {
      let earlier = try await self.host.activity(of: scope.visitor, before: last, limit: Self.page + 1)
      guard read == self.reads else {
        return
      }
      self.entries += earlier.prefix(Self.page)
      self.hasEarlier = earlier.count > Self.page
    } catch {
      guard read == self.reads else {
        return
      }
      self.problem = "Your server's activity couldn't be read: \(error.localizedDescription)"
    }
  }

  // MARK: - Who

  /// Everyone on now, as who they are in the activity: those seen already, or as they are now,
  /// for anyone whose arrival hasn't been written yet.
  var onNow: [HotlineServerVisitor] {
    var seen = Set<HotlineServerVisitor.ID>()
    return self.host.people.compactMap { person in
      guard seen.insert(person.visitor).inserted else {
        return nil
      }
      return self.visitor(person.visitor) ?? HotlineServerVisitor(
        id: person.visitor, name: person.name, iconID: person.iconID, login: person.login,
        address: person.address, lastSeen: .now, visits: 1
      )
    }
  }

  /// Everyone else seen, the most recently seen first.
  var notOnNow: [HotlineServerVisitor] {
    let on = Set(self.host.people.map(\.visitor))
    return self.visitors.filter { !on.contains($0.id) }
  }

  func visitor(_ id: HotlineServerVisitor.ID) -> HotlineServerVisitor? {
    self.visitors.first { $0.id == id }
  }

  /// Who's shown: everyone, or one of them, as they were last seen, or are on now.
  var shownVisitor: HotlineServerVisitor? {
    guard let id = self.scope.visitor else {
      return nil
    }
    return self.onNow.first { $0.id == id } ?? self.visitor(id)
  }

  /// The people on now who are `visitor`, as one person can be on more than once.
  func people(_ visitor: HotlineServerVisitor.ID) -> [HotlineServerPerson] {
    self.host.people.filter { $0.visitor == visitor }
  }

  /// Whether a visitor matches what's searched for: their names, account or address.
  static func matches(_ visitor: HotlineServerVisitor, _ search: String) -> Bool {
    let search = search.trimmingCharacters(in: .whitespaces)
    guard !search.isEmpty else {
      return true
    }
    let said = [visitor.name, visitor.login, visitor.address].compactMap { $0 } + visitor.otherNames
    return said.contains { $0.localizedCaseInsensitiveContains(search) }
  }
}
#endif
