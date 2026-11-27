import Foundation
import NetSocket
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

  @Test func accountsThatManageAccountsNeedAPassword() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let host = try await local.connectAsAdmin()
    defer { Task { await host.disconnect() } }
    var manager = HotlineUserAccessOptions.guest
    manager.insert(.canModifyUsers)

    // Not made without one, from Hotline, which is told why.
    let refused = await #expect(throws: HotlineClientError.self) {
      try await host.client.createUser(name: "Mod", login: "mod", password: nil, access: manager.rawValue)
    }
    if case .serverError(_, let message)? = refused {
      #expect(message == HotlineServer.AccountFailure.needsPassword.localizedDescription)
    } else {
      Issue.record("Refused without saying why: \(String(describing: refused))")
    }

    // Nor has it taken away, from Hotline or from the app.
    try await host.client.createUser(name: "Mod", login: "mod", password: "modpass", access: manager.rawValue)
    await #expect(throws: HotlineClientError.self) {
      try await host.client.setUser(name: "Mod", login: "mod", newLogin: nil, password: "", access: manager.rawValue)
    }
    await #expect(throws: HotlineServer.AccountFailure.needsPassword) {
      try await local.server.save(HotlineServerAccount(login: "mod", name: "Mod", access: manager), replacing: "mod")
    }
    await (try await local.connect(login: "mod", password: "modpass")).disconnect()

    // Nor can one without a password be let manage accounts.
    try await host.client.createUser(name: "Bea", login: "bea", password: nil, access: HotlineUserAccessOptions.guest.rawValue)
    await #expect(throws: HotlineClientError.self) {
      try await host.client.setUser(name: "Bea", login: "bea", newLogin: nil, password: nil, access: manager.rawValue)
    }
    #expect(try await local.database.account(login: "bea")?.managesAccounts == false)

    // Or only see accounts, which would hand out every login to guess at.
    var reader = HotlineUserAccessOptions.guest
    reader.insert(.canOpenUsers)
    await #expect(throws: HotlineClientError.self) {
      try await host.client.createUser(name: "Reader", login: "reader", password: nil, access: reader.rawValue)
    }
    try await host.client.createUser(name: "Reader", login: "reader", password: "readpass", access: reader.rawValue)

    // One that has none anyway, as from an import, can't be logged in as.
    try await local.database.insert(HotlineServerAccount(login: "old", name: "Old", access: manager))
    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect(login: "old", password: "")
    }

    // Nor can guests come in while the guest account could delete accounts, which would let
    // everyone do that.
    var guest = try #require(await local.database.account(login: "guest"))
    guest.access.insert(.canDeleteUsers)
    await #expect(throws: HotlineServer.AccountFailure.needsPassword) {
      try await local.server.save(guest, replacing: "guest")
    }
    try await local.database.update(guest, login: "guest")
    await #expect(throws: HotlineClientError.self) {
      _ = try await local.connect()
    }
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

  // MARK: - Saved All at Once, as Classic Admin Windows Do

  @Test func aClassicAdminWindowSavesEveryChangeAtOnce() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    for (login, password) in [("bea", "hunter2"), ("cal", "pw"), ("dee", nil)] as [(String, String?)] {
      try await local.database.insert(HotlineServerAccount(login: login, name: login.capitalized, access: .guest, password: password.map { HotlineServerPassword($0, iterations: 1_000) }))
    }
    let chief = try await Self.classic(on: local)
    defer { Task { await chief.close() } }
    let guest = HotlineUserAccessOptions.guest.rawValue

    var save = await chief.transaction(.updateUser)
    save.fields = [
      // Deleted, as only the login it had says.
      Self.record(had: "dee"),
      // Renamed, keeping its password, as a window sends a single zero byte for one it didn't change.
      Self.record(had: "bea", login: "bee", password: [0], name: "Beatrice", access: guest),
      // Its password removed, as one sent without any is.
      Self.record(had: "cal", login: "cal", name: "Cal", access: guest),
      // The login the rename freed, made again, as each change is made after the one before.
      Self.record(login: "bea", password: Self.inverted("again"), name: "New Bea", access: guest),
    ]
    #expect(try await chief.request(save).errorCode == 0)

    #expect(try await local.database.account(login: "dee") == nil)
    let bee = try #require(try await local.database.account(login: "bee"))
    #expect(bee.name == "Beatrice" && bee.password?.matches("hunter2") == true)
    #expect(try await local.database.account(login: "cal")?.password == nil)
    let bea = try #require(try await local.database.account(login: "bea"))
    #expect(bea.name == "New Bea" && bea.password?.matches("again") == true)
  }

  @Test func aSaveFromAClassicAdminWindowIsAllOrNothing() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    try await local.database.insert(HotlineServerAccount(login: "bea", name: "Bea", access: .guest, password: HotlineServerPassword("hunter2", iterations: 1_000)))
    let chief = try await Self.classic(on: local)
    defer { Task { await chief.close() } }
    let guest = HotlineUserAccessOptions.guest.rawValue
    func save(_ records: [HotlineTransactionField]) async throws -> String? {
      var save = await chief.transaction(.updateUser)
      save.fields = records
      return try await chief.request(save).getField(type: .errorText)?.getString()
    }

    // One that can't be made, and none of them are, not even those before it.
    #expect(try await save([
      Self.record(login: "fay", password: Self.inverted("pw"), name: "Fay", access: guest),
      Self.record(had: "bea", login: "bee", password: [0], name: "Bea", access: guest),
      Self.record(login: "bee", name: "Another Bee", access: guest),
    ]) == "There's already an account called bee.")
    #expect(try await local.database.account(login: "fay") == nil)
    #expect(try await local.database.account(login: "bea") != nil)

    // Checked as they'd be on their own, after what comes before them: the second of two that can
    // manage accounts can't go too.
    #expect(try await save([Self.record(had: "admin"), Self.record(had: "chief")]) == "That's the last account that can manage accounts, so it can't be deleted.")
    #expect(try await local.database.account(login: "admin") != nil)
    #expect(try await save([Self.record(had: "guest", login: "visitor", name: "Guest", access: guest)]) == HotlineServer.AccountFailure.guestsHaveNoLogin.localizedDescription)
    #expect(try await save([Self.record(had: "bea", login: "bea", name: "Bea", access: HotlineUserAccessOptions.admin.rawValue)]) == HotlineServer.AccountFailure.needsPassword.localizedDescription)
    #expect(try await save([Self.record(had: "nobody", login: "nobody", name: "Nobody", access: guest)]) == "There's no account called nobody.")

    // Only what someone can do with accounts, and give.
    let editor = try await Self.classic(on: local, login: "editor", access: HotlineUserAccessOptions.guest.union([.canOpenUsers, .canModifyUsers]))
    defer { Task { await editor.close() } }
    var request = await editor.transaction(.updateUser)
    request.fields = [Self.record(login: "gus", name: "Gus", access: guest)]
    #expect(try await editor.request(request).getField(type: .errorText)?.getString() == "You can't make accounts on this server.")
    request = await editor.transaction(.updateUser)
    request.fields = [Self.record(had: "bea")]
    #expect(try await editor.request(request).getField(type: .errorText)?.getString() == "You can't delete accounts on this server.")
    request = await editor.transaction(.updateUser)
    request.fields = [Self.record(had: "bea", login: "bea", password: [0], name: "Bea", access: HotlineUserAccessOptions([.canOpenUsers, .canDisconnectUsers]).rawValue)]
    #expect(try await editor.request(request).getField(type: .errorText)?.getString() == "You can't give an account access you don't have.")
    #expect(try await local.database.account(login: "bea")?.access == .guest)
  }

  /// A classic client, logged in with an account of `access`, made for it, and agreed.
  static func classic(on local: LocalServer, login: String = "chief", access: HotlineUserAccessOptions = .admin) async throws -> RawClient {
    try await local.database.insert(HotlineServerAccount(login: login, name: login.capitalized, access: access, password: HotlineServerPassword("secret", iterations: 1_000)))
    let client = try await RawClient.connect(to: local.port)
    _ = try await client.handshake()
    #expect(try await client.logIn(version: 190, name: login.capitalized, login: login, password: "secret").errorCode == 0)
    var agreed = await client.transaction(.agreed)
    agreed.setFieldText(type: .userName, val: login.capitalized, encoding: .macOSRoman)
    _ = try await client.request(agreed)
    return client
  }

  /// An account as a classic admin window saves it with the rest, in a list of its own: the login
  /// it had, unless it's new, inverted, and then what it is now, of what's given.
  static func record(had: String? = nil, login: String? = nil, password: [UInt8]? = nil, name: String? = nil, access: UInt64? = nil) -> HotlineTransactionField {
    var fields: [HotlineTransactionField] = []
    if let had {
      fields.append(HotlineServerText.obfuscatedField(.data, had, encoding: .macOSRoman))
    }
    if let login {
      fields.append(HotlineServerText.obfuscatedField(.userLogin, login, encoding: .macOSRoman))
    }
    if let password {
      fields.append(RawClient.field(.userPassword, password))
    }
    if let name {
      fields.append(HotlineTransactionField(type: .userName, text: name, encoding: .macOSRoman))
    }
    if let access {
      fields.append(HotlineTransactionField(type: .userAccess, val: access))
    }
    var data = Data()
    data.append(UInt16(fields.count), endian: .big)
    for field in fields {
      data.append(field.type.rawValue, endian: .big)
      data.append(field.dataSize, endian: .big)
      data.append(contentsOf: field.data)
    }
    return RawClient.field(.data, Array(data))
  }

  /// A password as classic clients send it, each byte inverted.
  static func inverted(_ text: String) -> [UInt8] {
    Array(text.utf8).map { 0xFF - $0 }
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

  @Test func theAccountEditorTakesNoMoreThanServersKeep() {
    let limit = AccountDetailsView.nameLimit
    #expect(AccountDetailsView.limited(String(repeating: "a", count: 70), characters: limit.characters, bytes: limit.bytes) == String(repeating: "a", count: 64))
    // A letter piled with accents is one character, but every byte of it counts.
    let piled = "e" + String(repeating: "\u{301}", count: 100)
    #expect(piled.count == 1)
    #expect(AccountDetailsView.limited(piled + piled, characters: limit.characters, bytes: limit.bytes) == piled)
    // Passwords count by bytes, as they're hashed.
    #expect(AccountDetailsView.limited(String(repeating: "é", count: 200), characters: .max, bytes: AccountDetailsView.passwordLimit) == String(repeating: "é", count: 128))
    #expect(AccountDetailsView.limited("short", characters: .max, bytes: AccountDetailsView.passwordLimit) == "short")
  }
}
