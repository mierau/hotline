#if os(macOS)
import Foundation

/// What's happened on the server, as the Activity window shows it, and banning whoever's been
/// seen, whether or not they're on.
extension ServerHost {
  /// Something asking the Activity window to show someone, or everyone.
  struct ActivityRequest: Equatable {
    let id = UUID()
    let visitor: HotlineServerVisitor.ID?
  }

  /// Asks the Activity window, once it's open, to show `visitor`, or everyone for nil.
  func requestActivity(of visitor: HotlineServerVisitor.ID?) {
    self.activityRequest = ActivityRequest(visitor: visitor)
  }

  /// Everyone seen in the days activity's kept for, the most recently seen first.
  func visitors() async throws -> [HotlineServerVisitor] {
    let server = try await self.prepare()
    let since = Date.now.addingTimeInterval(-Double(self.configuration.activityDays) * 86_400)
    return try await server.database.visitors(since: since)
  }

  /// What happened, the latest first: to or by `visitor`, or on the whole server for nil.
  func activity(of visitor: HotlineServerVisitor.ID?, before last: HotlineServerActivity? = nil, limit: Int = 200) async throws -> [HotlineServerActivity] {
    let server = try await self.prepare()
    return try await server.database.activity(of: visitor, before: last, limit: limit)
  }

  /// Forgets all of it.
  func clearActivity() async {
    guard let server = try? await self.prepare() else {
      return
    }
    do {
      try await server.database.clearActivity()
    } catch {
      self.problem = HostProblem("Your server's activity couldn't be cleared: \(error.localizedDescription)")
    }
    self.activityChanged()
  }

  /// Whether where `visitor` last came from is banned.
  func isBanned(_ visitor: HotlineServerVisitor) -> Bool {
    guard let server = self.server, let address = visitor.address else {
      return false
    }
    return server.isBanned(address)
  }

  /// Bans where `visitor` last came from, for `length`, or for good without one, for `reason`,
  /// whether or not they're on, disconnecting them if they are, and telling them why. This Mac
  /// can't be banned.
  func ban(_ visitor: HotlineServerVisitor, for length: Duration?, reason: String? = nil) async {
    guard let address = visitor.address, let server = try? await self.prepare() else {
      return
    }
    await server.ban(visitor: visitor.id, address: address, name: visitor.name, for: length, reason: reason)
  }

  /// Lets `visitor` back in, from where they last came from.
  func liftBan(_ visitor: HotlineServerVisitor) async {
    guard let address = visitor.address, let server = try? await self.prepare() else {
      return
    }
    await server.liftBan(address: address, visitor: visitor.id, name: visitor.name)
  }

  // MARK: - Bans

  /// Every ban on your server, the newest first, as Audience lists them, on or off.
  func bans() async -> [HotlineServerBan] {
    guard let server = try? await self.prepare() else {
      return []
    }
    return await server.bans()
  }

  /// Bans what you typed, an address or a range of them, for `length`, as who `name` says, for
  /// `reason`. Throws why not, as `HotlineServerBan.Problem` says it, or for the database.
  func ban(_ typed: String, name: String, reason: String, for length: HotlineServerBan.Length) async throws {
    let server = try await self.prepare()
    try await server.ban(typed, name: name, reason: reason, for: length)
  }

  /// Lifts each of these bans, letting anyone they kept out back in, unless another still does.
  func liftBans(_ bans: [HotlineServerBan]) async {
    guard let server = try? await self.prepare() else {
      return
    }
    for ban in bans {
      await server.liftBan(ban)
    }
  }
}
#endif
