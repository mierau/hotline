#if os(macOS)
import Foundation
import SQLite3

/// A server's activity: what's happened on it, written from its activity log, and read back by
/// who it was about, or all together.
extension HotlineServerDatabase {
  static let activityColumns = "id, kind, visitor, started, ended, name, icon, login, address, detail, count, actor, actor_name, client, secure"

  // MARK: - Writing

  /// Writes what's waiting in the activity log, all at once, and says whether there was any.
  /// What can't be written goes back to wait for the next time. Unless `keeping`, as while
  /// activity's kept for no time at all, it's let go of instead.
  @discardableResult
  public func writeActivity(keeping: Bool = true) throws -> Bool {
    let entries = self.activity.take()
    // Not kept at all, it's let go of, as soon as it's noted.
    guard !entries.isEmpty, keeping else {
      return false
    }
    do {
      try self.transaction {
        for entry in entries {
          try self.write(entry)
        }
      }
    } catch {
      self.activity.putBack(entries)
      throw error
    }
    return true
  }

  /// Writes an entry, or what's become of it, in place of what was written of it before.
  func write(_ entry: HotlineServerActivity) throws {
    try self.run("INSERT OR REPLACE INTO activity (\(Self.activityColumns)) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)", [
      .integer(entry.id),
      .text(entry.kind.rawValue),
      entry.visitor.map(Value.text) ?? .null,
      .double(entry.started.timeIntervalSince1970),
      entry.ended.map { .double($0.timeIntervalSince1970) } ?? .null,
      entry.name.map(Value.text) ?? .null,
      entry.iconID.map { .integer(Int64($0)) } ?? .null,
      entry.login.map(Value.text) ?? .null,
      entry.address.map(Value.text) ?? .null,
      entry.detail.map(Value.text) ?? .null,
      .integer(Int64(entry.count)),
      entry.actor.map(Value.text) ?? .null,
      entry.actorName.map(Value.text) ?? .null,
      entry.clientVersion.map { .integer(Int64($0)) } ?? .null,
      entry.isSecure.map { .integer($0 ? 1 : 0) } ?? .null,
    ])
  }

  /// Ends visits and transfers that were never ended, as when Hotline quit without stopping the
  /// server, as of when they started, since when they ended isn't known. A transfer's says it was
  /// still going, which is shown as ended by the server stopping.
  func endUnfinished() throws {
    try self.run("UPDATE activity SET ended = started WHERE kind IN ('visit', 'downloaded', 'uploaded') AND ended IS NULL")
  }

  // MARK: - Reading

  /// What happened, the latest first: to or by one visitor, or on the whole server for nil.
  ///
  /// - Parameter last: The earliest entry read so far, to read what came before it.
  public func activity(of visitor: HotlineServerVisitor.ID?, before last: HotlineServerActivity? = nil, limit: Int = 200) throws -> [HotlineServerActivity] {
    var conditions: [String] = []
    var values: [Value] = []
    if let visitor {
      values.append(.text(visitor))
      conditions.append("(visitor = ?\(values.count) OR actor = ?\(values.count))")
    }
    if let last {
      values.append(.double(last.started.timeIntervalSince1970))
      values.append(.integer(last.id))
      conditions.append("(started < ?\(values.count - 1) OR (started = ?\(values.count - 1) AND id < ?\(values.count)))")
    }
    values.append(.integer(Int64(max(0, limit))))
    let filter = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
    return try self.rows("SELECT \(Self.activityColumns) FROM activity\(filter) ORDER BY started DESC, id DESC LIMIT ?\(values.count)", values) { row in
      Self.activity(from: row)
    }.compactMap { $0 }
  }

  /// Everyone seen since `date`, the most recently seen first: how often they came, were turned
  /// away, as by a scan or otherwise, and failed to log in, who they were last, and the other names
  /// they've used. Those only named in accounts, and never seen, aren't.
  public func visitors(since date: Date, limit: Int = 500) throws -> [HotlineServerVisitor] {
    let since = Value.double(date.timeIntervalSince1970)
    let accounts = "('accountCreated', 'accountChanged', 'accountDeleted')"
    var visitors = try self.rows("""
      SELECT visitor, MAX(COALESCE(ended, started)) AS seen, SUM(kind = 'visit'),
        SUM(CASE WHEN kind = 'turnedAway' THEN count ELSE 0 END),
        SUM(CASE WHEN kind = 'failedLogin' THEN count ELSE 0 END),
        SUM(CASE WHEN kind = 'turnedAway' AND detail = 'notHotline' THEN count ELSE 0 END)
      FROM activity WHERE visitor IS NOT NULL AND started >= ?1
      GROUP BY visitor HAVING SUM(kind NOT IN \(accounts)) > 0
      ORDER BY seen DESC LIMIT ?2
      """, [since, .integer(Int64(max(0, limit)))]) { row in
      HotlineServerVisitor(
        id: row.text(0) ?? "", lastSeen: Date(timeIntervalSince1970: row.double(1)),
        visits: row.int(2), turnedAway: row.int(3), failedLogins: row.int(4), scans: row.int(5)
      )
    }
    guard !visitors.isEmpty else {
      return []
    }

    // Who they were last: their icon, account, and where they came from.
    let latest = try self.rows("""
      SELECT visitor, icon, login, address FROM activity WHERE id IN (
        SELECT MAX(id) FROM activity
        WHERE visitor IS NOT NULL AND started >= ?1 AND kind IN ('visit', 'turnedAway', 'failedLogin')
        GROUP BY visitor)
      """, [since]) { row in
      (visitor: row.text(0) ?? "", icon: row.optionalInt64(1), login: row.text(2), address: row.text(3))
    }
    // The names they've gone by, the latest first.
    let names = try self.rows("""
      SELECT visitor, name, MAX(id) AS latest FROM activity
      WHERE visitor IS NOT NULL AND started >= ?1 AND name IS NOT NULL AND name != '' AND kind IN ('visit', 'renamed')
      GROUP BY visitor, name ORDER BY latest DESC
      """, [since]) { row in
      (visitor: row.text(0) ?? "", name: row.text(1) ?? "")
    }

    let latestByVisitor = Dictionary(latest.map { ($0.visitor, $0) }, uniquingKeysWith: { first, _ in first })
    let namesByVisitor = Dictionary(grouping: names, by: \.visitor)
    for index in visitors.indices {
      let id = visitors[index].id
      if let latest = latestByVisitor[id] {
        visitors[index].iconID = latest.icon.flatMap { UInt16(exactly: $0) }
        visitors[index].login = latest.login
        visitors[index].address = latest.address
      }
      let used = namesByVisitor[id]?.map(\.name) ?? []
      visitors[index].name = used.first
      visitors[index].otherNames = Array(used.dropFirst().prefix(Self.otherNamesShown))
    }
    return visitors
  }

  /// The most other names a visitor's shown with.
  static let otherNamesShown = 3


  // MARK: - Forgetting

  /// Forgets what started before `date`, but for visits still going on, and keeps no more than
  /// so many lines of chat, and so much else, the latest of each, so chat can't push out
  /// anything else, however much of it there is.
  public func pruneActivity(before date: Date, keepingChat chat: Int, keepingOther other: Int) throws {
    try self.run("DELETE FROM activity WHERE started < ?1 AND NOT (kind = 'visit' AND ended IS NULL)", [.double(date.timeIntervalSince1970)])
    // Posts too, as what anyone can say, so a flood of them can't push out the rest.
    let chatKinds = "('chat', 'emote', 'boardPost', 'articlePosted')"
    try self.run("""
      DELETE FROM activity WHERE kind IN \(chatKinds) AND id <= (
        SELECT id FROM activity WHERE kind IN \(chatKinds) ORDER BY id DESC LIMIT 1 OFFSET ?1)
      """, [.integer(Int64(max(0, chat)))])
    try self.run("""
      DELETE FROM activity WHERE kind NOT IN \(chatKinds) AND id <= (
        SELECT id FROM activity WHERE kind NOT IN \(chatKinds) ORDER BY id DESC LIMIT 1 OFFSET ?1)
      """, [.integer(Int64(max(0, other)))])
  }

  /// Forgets all of it.
  public func clearActivity() throws {
    try self.run("DELETE FROM activity")
    self.activity.forgetRuns()
  }

  // MARK: - Rows

  static func activity(from row: Row) -> HotlineServerActivity? {
    guard let kind = HotlineServerActivity.Kind(rawValue: row.text(1) ?? "") else {
      return nil
    }
    return HotlineServerActivity(
      id: row.int64(0),
      kind: kind,
      visitor: row.text(2),
      started: Date(timeIntervalSince1970: row.double(3)),
      ended: row.optionalDouble(4).map(Date.init(timeIntervalSince1970:)),
      name: row.text(5),
      iconID: row.optionalInt64(6).flatMap { UInt16(exactly: $0) },
      login: row.text(7),
      address: row.text(8),
      detail: row.text(9),
      count: row.int(10),
      actor: row.text(11),
      actorName: row.text(12),
      clientVersion: row.optionalInt64(13).map(Int.init),
      isSecure: row.optionalInt64(14).map { $0 != 0 }
    )
  }
}
#endif
