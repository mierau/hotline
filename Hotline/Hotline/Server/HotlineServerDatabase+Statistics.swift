#if os(macOS)
import Foundation
import SQLite3

/// How busy a server's been, an hour to a row: counts of what happened, and bytes sent and taken
/// in, written from its counter along with its activity.
extension HotlineServerDatabase {
  static let statisticsColumns = "hour, visits, chat_messages, private_messages, downloads, uploads, bytes_sent, bytes_received"

  /// Adds what's been counted to the hours it was counted in, all at once. What can't be written
  /// goes back to wait for the next time.
  public func writeStatistics() throws {
    let hours = self.statistics.take()
    guard !hours.isEmpty else {
      return
    }
    do {
      try self.transaction {
        for (hour, counts) in hours where !counts.isEmpty {
          try self.add(counts, to: hour)
        }
      }
    } catch {
      self.statistics.putBack(hours)
      throw error
    }
  }

  /// Adds counts to an hour's, making its row if there isn't one.
  func add(_ counts: HotlineServerStatistics, to hour: Int64) throws {
    try self.run("""
      INSERT INTO statistics (\(Self.statisticsColumns)) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
      ON CONFLICT(hour) DO UPDATE SET
        visits = visits + excluded.visits, chat_messages = chat_messages + excluded.chat_messages,
        private_messages = private_messages + excluded.private_messages, downloads = downloads + excluded.downloads,
        uploads = uploads + excluded.uploads, bytes_sent = bytes_sent + excluded.bytes_sent,
        bytes_received = bytes_received + excluded.bytes_received
      """, [
      .integer(hour), .integer(Int64(counts.visits)), .integer(Int64(counts.chatMessages)),
      .integer(Int64(counts.privateMessages)), .integer(Int64(counts.downloads)), .integer(Int64(counts.uploads)),
      .integer(counts.bytesSent), .integer(counts.bytesReceived),
    ])
  }

  /// How busy it's been from the hour `date` is in, as written, and as counted and not written yet.
  public func statistics(since date: Date) throws -> HotlineServerStatistics {
    let hour = HotlineServerCounter.hour(of: date)
    let written = try self.rows("""
      SELECT SUM(visits), SUM(chat_messages), SUM(private_messages), SUM(downloads), SUM(uploads), SUM(bytes_sent), SUM(bytes_received)
      FROM statistics WHERE hour >= ?1
      """, [.integer(hour)]) { row in
      HotlineServerStatistics(
        visits: row.int(0), chatMessages: row.int(1), privateMessages: row.int(2), downloads: row.int(3),
        uploads: row.int(4), bytesSent: row.int64(5), bytesReceived: row.int64(6)
      )
    }.first ?? HotlineServerStatistics()
    return written + self.statistics.waiting(since: hour)
  }

  /// How busy each hour's been from the hour `date` is in, as written, and as counted and not
  /// written yet, by the hour, as hours since 1970. Hours nothing was counted in are left out.
  public func hourlyStatistics(since date: Date) throws -> [Int64: HotlineServerStatistics] {
    let since = HotlineServerCounter.hour(of: date)
    var hours: [Int64: HotlineServerStatistics] = [:]
    let written = try self.rows("SELECT \(Self.statisticsColumns) FROM statistics WHERE hour >= ?1", [.integer(since)]) { row in
      (hour: row.int64(0), counts: Self.statistics(from: row))
    }
    for (hour, counts) in written {
      hours[hour] = counts
    }
    for (hour, counts) in self.statistics.waitingHours(since: since) {
      hours[hour] = (hours[hour] ?? HotlineServerStatistics()) + counts
    }
    return hours
  }

  /// Forgets hours before the one `date` is in.
  public func pruneStatistics(before date: Date) throws {
    try self.run("DELETE FROM statistics WHERE hour < ?1", [.integer(HotlineServerCounter.hour(of: date))])
  }

  /// An hour's counts from a row, each kept to what can be counted, as a database from elsewhere
  /// could say anything.
  static func statistics(from row: Row) -> HotlineServerStatistics {
    func count(_ column: Int32) -> Int {
      Int((0...Int64(Int32.max)).clamp(row.int64(column)))
    }
    func bytes(_ column: Int32) -> Int64 {
      max(0, row.int64(column))
    }
    return HotlineServerStatistics(
      visits: count(1), chatMessages: count(2), privateMessages: count(3), downloads: count(4),
      uploads: count(5), bytesSent: bytes(6), bytesReceived: bytes(7)
    )
  }

  /// How many hours of statistics are kept, about a year and a month.
  static let statisticsKept: TimeInterval = 400 * 86_400
}
#endif
