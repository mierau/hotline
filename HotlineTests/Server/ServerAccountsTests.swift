import Foundation
import Testing
@testable import Hotline

/// Accounts, as admins manage them from Hotline, and as the host does from the app.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerAccountsTests {
  @Test func everyServerStartsWithAnAdminAndAGuestAccount() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let accounts = try await local.database.accounts()
    #expect(Set(accounts.map(\.login)) == ["admin", "guest"])
    // No one knows the admin's password until it's set.
    #expect(accounts.first { $0.login == "admin" }?.password != nil)
    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect(login: "admin", password: "")
    }
  }

  @Test func adminsManageAccountsFromTheClient() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }

    try await host.client.createUser(name: "Bea", login: "bea", password: "hunter2", access: HotlineUserAccessOptions.guest.rawValue)
    #expect(Set(try await host.client.getAccounts().map(\.login)) == ["admin", "bea", "guest"])
    await (try await local.connect(login: "bea", password: "hunter2")).disconnect()

    // Renamed, keeping the password.
    try await host.client.setUser(name: "Beatrice", login: "bea", newLogin: "bee", password: nil, access: HotlineUserAccessOptions.guest.rawValue)
    await (try await local.connect(login: "bee", password: "hunter2")).disconnect()
    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect(login: "bea", password: "hunter2")
    }

    // Its password removed, then the account.
    try await host.client.setUser(name: "Beatrice", login: "bee", newLogin: nil, password: "", access: HotlineUserAccessOptions.guest.rawValue)
    await (try await local.connect(login: "bee", password: "")).disconnect()
    try await host.client.deleteUser(login: "bee")
    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect(login: "bee", password: "")
    }
  }

  @Test func theLastAccountThatManagesAccountsStays() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }

    await #expect(throws: HotlineClientError.self) {
      try await host.client.deleteUser(login: "admin")
    }
    await #expect(throws: HotlineClientError.self) {
      try await host.client.setUser(name: "Administrator", login: "admin", newLogin: nil, password: nil, access: HotlineUserAccessOptions.guest.rawValue)
    }
    await #expect(throws: HotlineServer.AccountFailure.self) {
      try await local.server.deleteAccount(login: "admin")
    }
    #expect(try await local.database.account(login: "admin")?.managesAccounts == true)
  }

  @Test func changesToAnAccountReachThoseLoggedInWithIt() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    try await local.database.insert(HotlineServerAccount(login: "bea", name: "Bea", access: .guest))
    let bea = try await local.connect(name: "Bea", login: "bea")
    defer { Task { await bea.disconnect() } }

    var access = HotlineUserAccessOptions.guest
    access.remove(.canSendChat)
    try await local.server.save(HotlineServerAccount(login: "bea", name: "Bea", access: access), replacing: "bea")
    let updated = await bea.events.first { if case .userAccess(let access) = $0, !access.contains(.canSendChat) { access } else { nil } }
    #expect(updated != nil)
  }

  @Test func guestsCantSeeAccounts() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    await #expect(throws: HotlineClientError.self) {
      _ = try await ada.client.getAccounts()
    }
  }

  @Test func oneTimeAdminLoginsWorkOnceAndOnlyHere() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let (login, password) = await local.server.issueLocalAdminLogin()

    let host = try await local.connect(name: "Host", login: login, password: password)
    let access = await host.events.first { event -> HotlineUserAccessOptions? in
      if case .userAccess(let access) = event { access } else { nil }
    }
    #expect(access == .admin)
    await host.disconnect()

    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect(name: "Host", login: login, password: password)
    }
  }

  @Test func passwordsAreKeptAsSaltedHashes() {
    let one = HotlineServerPassword("hunter2", iterations: 1_000)
    let two = HotlineServerPassword("hunter2", iterations: 1_000)
    #expect(one.salt != two.salt)
    #expect(one.hash != two.hash)
    #expect(one.matches("hunter2"))
    #expect(!one.matches("hunter3"))
    #expect(!one.matches(""))
  }
}
