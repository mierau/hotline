#if os(macOS)
import Foundation

/// The server's accounts, managed directly, with the same screens as other servers' accounts.
extension ServerHost: AccountManaging {
  /// This Mac's host can do anything with their own server's accounts.
  var access: HotlineUserAccessOptions? {
    .admin
  }

  func getAccounts() async throws -> [HotlineAccount] {
    let server = try await self.prepare()
    return try await server.database.accounts().map { account in
      var listed = HotlineAccount(account.name, account.login, account.access)
      listed.password = ""
      listed.persisted = true
      return listed
    }
  }

  func createUser(name: String, login: String, password: String?, access: UInt64) async throws {
    let server = try await self.prepare()
    let hash = try await Self.hash(password)
    try await server.save(HotlineServerAccount(login: login, name: name, access: HotlineUserAccessOptions(rawValue: access), password: hash), replacing: nil)
  }

  func setUser(name: String, login: String, newLogin: String?, password: String?, access: UInt64) async throws {
    let server = try await self.prepare()
    guard var account = try await server.database.account(login: login) else {
      throw HotlineServerDatabase.Failure.noSuchAccount(login)
    }
    account.name = name
    account.login = newLogin ?? login
    account.access = HotlineUserAccessOptions(rawValue: access)
    if let password {
      account.password = try await Self.hash(password)
    }
    try await server.save(account, replacing: login)
  }

  func deleteUser(login: String) async throws {
    try await self.prepare().deleteAccount(login: login)
  }

  /// Guests' account, as the account screens have it, for what guests can do to be shown, and
  /// changed, where it matters, or nil if it can't be read.
  func guestAccount() async -> HotlineAccount? {
    guard let server = try? await self.prepare(), let account = try? await server.database.account(login: HotlineServer.guestLogin) else {
      return nil
    }
    var listed = HotlineAccount(account.name, account.login, account.access)
    listed.password = ""
    listed.persisted = true
    return listed
  }

  /// A password's hash, worked out on the server's threads, or nil for no password.
  private static func hash(_ password: String?) async throws -> HotlineServerPassword? {
    guard let password, !password.isEmpty else {
      return nil
    }
    guard password.utf8.count <= HotlineServerPassword.maximumLength else {
      throw HotlineServer.AccountFailure.passwordTooLong
    }
    return try await HotlineServerWork.run {
      HotlineServerPassword(password)
    }
  }
}

/// Guests come in or are kept out with Allow guests, which the account screens can turn too.
extension ServerHost: GuestSwitching {
  var allowsGuests: Bool {
    get {
      self.configuration.allowsGuests
    }
    set {
      self.update { $0.allowsGuests = newValue }
    }
  }
}
#endif
