#if os(macOS)
import Foundation
import os

/// What's happened, as it happens, waiting to be written. It's noted at once, under a lock, by
/// the server, and by its gate as connections arrive, and written to the database all together
/// every second or so, so a busy server doesn't keep the disk busy too.
///
/// What keeps happening is counted while it does: a run of it is one entry, until it stops for a
/// while, and then the next starts another. Entries are numbered here, as they're made, so one
/// still going on, like a visit, can be changed before it's written.
final class HotlineServerActivityLog: Sendable {
  /// What a run of things is counted by: what it is, who it's from, and anything else that tells
  /// one run from another, like why connections were turned away.
  private struct Run: Hashable {
    let kind: HotlineServerActivity.Kind
    let visitor: HotlineServerVisitor.ID?
    let key: String?
  }

  private struct Counting {
    var entry: HotlineServerActivity
    var last: Date
    let lull: TimeInterval
  }

  private struct State {
    var nextID: Int64
    /// Entries to write, new and changed, by id.
    var waiting: [Int64: HotlineServerActivity] = [:]
    /// What's going on, visits and transfers, by id.
    var ongoing: [Int64: HotlineServerActivity] = [:]
    var runs: [Run: Counting] = [:]
    /// How many runs of each kind are being counted.
    var runsOfKind: [HotlineServerActivity.Kind: Int] = [:]
    /// Entries let go of as too many were waiting to be written, as when the disk's full.
    var lost = 0
  }

  /// The most entries waiting to be written, and runs of one kind being counted, at once, however
  /// much is happening. Runs of a kind past that are counted together, as from many places, so a
  /// flood of one kind doesn't take the room of any other.
  static let maxWaiting = 20_000
  static let maxRuns = 1_000
  /// What runs past `maxRuns` are counted by, as `detail`.
  static let manyPlaces = "many"

  private let state: OSAllocatedUnfairLock<State>
  /// What's told when something's waiting to be written that wasn't, to write it soon.
  private let waking = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

  /// - Parameter lastID: The highest id already written, which new entries' come after.
  init(after lastID: Int64) {
    self.state = OSAllocatedUnfairLock(initialState: State(nextID: lastID + 1))
  }

  /// Says to call `wake` whenever something's waiting to be written that wasn't, as what writes
  /// it rests in between, or not to, for nil.
  func whenWaiting(_ wake: (@Sendable () -> Void)?) {
    self.waking.withLock { $0 = wake }
  }

  /// Whether anything's waiting to be written.
  var hasWaiting: Bool {
    self.state.withLock { !$0.waiting.isEmpty }
  }

  /// Changes what's noted, then wakes what writes it, when something's waiting that wasn't.
  private func noting<T: Sendable>(_ change: (inout State) -> T) -> T {
    let (result, woke) = self.state.withLockUnchecked { state in
      let wasWaiting = !state.waiting.isEmpty
      let result = change(&state)
      return (result, !wasWaiting && !state.waiting.isEmpty)
    }
    if woke, let wake = self.waking.withLock({ $0 }) {
      wake()
    }
    return result
  }

  /// Notes something that happened at once, and gives back its id.
  @discardableResult
  func note(_ entry: HotlineServerActivity) -> Int64? {
    self.noting { state in
      guard state.waiting.count < Self.maxWaiting else {
        state.lost += 1
        return nil
      }
      let id = state.nextID
      state.nextID += 1
      let entry = entry.with(id: id)
      state.waiting[id] = entry
      return id
    }
  }

  /// Notes something that goes on for a while, like a visit or a download, and gives back its id,
  /// to change it with as it goes, and end it with.
  func begin(_ entry: HotlineServerActivity) -> Int64 {
    self.noting { state in
      let id = state.nextID
      state.nextID += 1
      let entry = entry.with(id: id)
      state.ongoing[id] = entry
      // Always written, however much is waiting, as it's who was on, and what they did.
      state.waiting[id] = entry
      return id
    }
  }

  /// Changes something that's still going on.
  func change(_ id: Int64, _ change: (inout HotlineServerActivity) -> Void) {
    self.noting { state in
      guard var entry = state.ongoing[id] else {
        return
      }
      change(&entry)
      state.ongoing[id] = entry
      state.waiting[id] = entry
    }
  }

  /// Notes something going on ended, as `change` says how, unless it's ended already, as a
  /// download that finished has by the time its connection closes.
  func end(_ id: Int64, at date: Date = .now, _ change: (inout HotlineServerActivity) -> Void = { _ in }) {
    self.noting { state in
      guard var entry = state.ongoing.removeValue(forKey: id) else {
        return
      }
      entry.ended = date
      change(&entry)
      state.waiting[id] = entry
    }
  }

  /// Notes someone came in, and gives back their visit's id, to end it with when they leave.
  func beginVisit(_ visit: HotlineServerActivity) -> Int64 {
    self.begin(visit)
  }

  /// Notes someone left.
  func endVisit(_ id: Int64, at date: Date = .now) {
    self.end(id, at: date)
  }

  /// Counts something that keeps happening: into the run of it going on, if the last was less
  /// than `lull` ago, or else into a new one. `update` makes the entry say what it should, as
  /// its `count` shows how many it is now.
  ///
  /// - Parameter key: What else tells one run from another, as why they were turned away, which
  ///   a new run's `detail` starts as.
  func count(
    _ kind: HotlineServerActivity.Kind, visitor: HotlineServerVisitor.ID?, key: String? = nil,
    lull: Duration, at date: Date = .now, _ update: (inout HotlineServerActivity) -> Void = { _ in }
  ) {
    let lull = Double(lull.components.seconds) + Double(lull.components.attoseconds) / 1e18
    self.noting { state in
      var run = Run(kind: kind, visitor: visitor, key: key)
      if state.runs[run] == nil, state.runsOfKind[kind, default: 0] >= Self.maxRuns {
        // Too many going at once, as from a flood from all over: they're counted together.
        run = Run(kind: kind, visitor: nil, key: Self.manyPlaces)
      }
      var counting: Counting
      if let going = state.runs[run], date.timeIntervalSince(going.last) < going.lull {
        counting = going
        counting.entry.count += 1
        counting.entry.ended = date
        counting.last = date
      } else {
        guard state.waiting.count < Self.maxWaiting else {
          state.lost += 1
          return
        }
        let id = state.nextID
        state.nextID += 1
        let entry = HotlineServerActivity(id: id, kind: kind, visitor: run.visitor, started: date, ended: date, detail: run.key)
        counting = Counting(entry: entry, last: date, lull: lull)
        if state.runs[run] == nil {
          state.runsOfKind[kind, default: 0] += 1
        }
      }
      if run.key != Self.manyPlaces {
        update(&counting.entry)
      }
      state.runs[run] = counting
      state.waiting[counting.entry.id] = counting.entry
    }
  }

  /// Takes what's waiting to be written, oldest first, and lets go of runs that have stopped.
  func take(now: Date = .now) -> [HotlineServerActivity] {
    self.state.withLock { state in
      state.runs = state.runs.filter { now.timeIntervalSince($0.value.last) < $0.value.lull }
      state.runsOfKind = state.runs.keys.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 }
      let waiting = state.waiting.values.sorted { $0.id < $1.id }
      state.waiting.removeAll(keepingCapacity: true)
      return waiting
    }
  }

  /// Entries that were let go of without being written, since this was last asked.
  func takeLost() -> Int {
    self.state.withLock { state in
      defer { state.lost = 0 }
      return state.lost
    }
  }

  /// Makes sure new entries come after `id`, as after entries are put in from elsewhere.
  func advance(past id: Int64) {
    self.state.withLock { state in
      state.nextID = max(state.nextID, id < Int64.max ? id + 1 : id)
    }
  }

  /// Puts back what couldn't be written, unless something newer of the same is waiting.
  func putBack(_ entries: [HotlineServerActivity]) {
    self.noting { state in
      for entry in entries where state.waiting[entry.id] == nil && state.waiting.count < Self.maxWaiting {
        state.waiting[entry.id] = entry
      }
    }
  }

  /// Stops counting every run, so whatever happens next starts new ones, as after the activity's
  /// been cleared.
  func forgetRuns() {
    self.state.withLock { state in
      state.runs.removeAll()
      state.runsOfKind.removeAll()
    }
  }

  /// Notes connections turned away from `address`, or from everyone together when the server
  /// as a whole was too full or busy.
  func turnedAway(_ address: String, because reason: HotlineServerActivity.Reason, at date: Date = .now) {
    switch reason {
    case .full, .busy:
      self.count(.busy, visitor: nil, key: reason.rawValue, lull: Self.lull, at: date)
    default:
      self.count(.turnedAway, visitor: HotlineServerVisitor.address(address), key: reason.rawValue, lull: Self.lull, at: date) { entry in
        entry.address = address
      }
    }
  }

  /// How long things that keep happening, like connections turned away, can stop for and still
  /// be counted as one run.
  static let lull: Duration = .seconds(600)
}
#endif
