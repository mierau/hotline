#if os(macOS)
import Foundation

extension HotlineServer {
  // MARK: - Accounts, From Clients

  func listAccounts(_ request: HotlineTransaction, from id: Int) async {
    guard self.sessions[id]?.access.contains(.canOpenUsers) == true else {
      self.replyError(to: request, in: id, "You can't see accounts on this server.")
      return
    }
    let accounts = (try? await self.database.accounts()) ?? []
    self.reply(to: request, in: id) { reply, encoding in
      for account in accounts {
        reply.setFieldData(type: .data, val: Self.record(of: account, encoding: encoding))
      }
    }
  }

  /// One account, as classic admin windows open it.
  func openAccount(_ request: HotlineTransaction, from id: Int) async {
    guard self.sessions[id]?.access.contains(.canOpenUsers) == true else {
      self.replyError(to: request, in: id, "You can't see accounts on this server.")
      return
    }
    // Classic clients send this login as it is, though they invert every other one.
    let plain = request.getField(type: .userLogin)?.getString() ?? ""
    let inverted = HotlineServerText.deobfuscated(request.getField(type: .userLogin)) ?? ""
    let found: HotlineServerAccount?
    if let account = try? await self.database.account(login: plain) {
      found = account
    } else {
      found = try? await self.database.account(login: inverted)
    }
    guard let account = found else {
      self.replyError(to: request, in: id, "There's no account called \(HotlineServerText.name(plain)).")
      return
    }
    self.reply(to: request, in: id) { reply, encoding in
      reply.setFieldText(type: .userName, val: account.name, encoding: encoding)
      reply.fields.append(HotlineServerText.obfuscatedField(.userLogin, account.login, encoding: encoding))
      if account.password != nil {
        reply.fields.append(HotlineServerText.obfuscatedField(.userPassword, "x", encoding: encoding))
      }
      reply.setFieldUInt64(type: .userAccess, val: account.access.rawValue)
    }
  }

  func createAccount(_ request: HotlineTransaction, from id: Int) async {
    await self.accountChanges.take(isolation: self) {
      await self.createAccountNow(request, from: id)
    }
  }

  private func createAccountNow(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard session.access.contains(.canCreateUsers) else {
      self.replyError(to: request, in: id, "You can't make accounts on this server.")
      return
    }
    let login = HotlineServerText.name(HotlineServerText.deobfuscated(request.getField(type: .userLogin)) ?? "")
    guard !login.isEmpty else {
      self.replyError(to: request, in: id, "An account needs a login.")
      return
    }
    guard (try? await self.database.countAccounts()) ?? 0 < Self.maxAccounts else {
      self.replyError(to: request, in: id, "This server has as many accounts as it can keep.")
      return
    }
    // No one can give an account more than they can do themselves.
    let access = Self.access(request.getField(type: .userAccess)?.getUInt64() ?? 0)
    guard access.isSubset(of: session.access) else {
      self.replyError(to: request, in: id, "You can't give an account access you don't have.")
      return
    }
    let password = HotlineServerText.deobfuscated(request.getField(type: .userPassword)) ?? ""
    guard let hash = await self.hashForAccount(password, replying: request, in: id) else {
      return
    }
    let name = HotlineServerText.name(self.said(request.getField(type: .userName), limit: 1_024, from: id)?.text ?? "")
    let account = HotlineServerAccount(login: login, name: name.isEmpty ? login : name, access: access, password: hash)
    guard !Self.needsPassword(account) else {
      self.replyError(to: request, in: id, AccountFailure.needsPassword.localizedDescription)
      return
    }
    do {
      try await self.database.insert(account)
    } catch HotlineServerDatabase.Failure.accountExists {
      self.replyError(to: request, in: id, "There's already an account called \(login).")
      return
    } catch {
      self.replyError(to: request, in: id, "The account couldn't be saved.")
      return
    }
    self.reply(to: request, in: id)
    self.noteAccount(.accountCreated, account.login, by: session)
    self.eventSink.yield(.accountsChanged)
  }

  /// Saves changes to an account: its name, access, login, or password, which is left alone,
  /// removed, or replaced, as the client says.
  func changeAccount(_ request: HotlineTransaction, from id: Int) async {
    await self.accountChanges.take(isolation: self) {
      await self.changeAccountNow(request, from: id)
    }
  }

  private func changeAccountNow(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard session.access.contains(.canModifyUsers) else {
      self.replyError(to: request, in: id, "You can't change accounts on this server.")
      return
    }
    let newLogin = HotlineServerText.name(HotlineServerText.deobfuscated(request.getField(type: .userLogin)) ?? "")
    // When the login changes, the old one comes in the data field.
    let login = request.getField(type: .data).flatMap { HotlineServerText.deobfuscated($0) } ?? newLogin
    guard let existing = try? await self.database.account(login: login), !newLogin.isEmpty else {
      self.replyError(to: request, in: id, "There's no account called \(HotlineServerText.name(login)).")
      return
    }
    // No one can change an account that can do more than they can, or give it more than that.
    guard existing.access.isSubset(of: session.access) else {
      self.replyError(to: request, in: id, "You can't change an account that can do more than you can.")
      return
    }

    // Guests have no login of their own; the guest account only says what they can do.
    if existing.isGuests, HotlineServerAccount.key(for: newLogin) != existing.id {
      self.replyError(to: request, in: id, AccountFailure.guestsHaveNoLogin.localizedDescription)
      return
    }

    var account = existing
    account.login = newLogin
    let name = HotlineServerText.name(self.said(request.getField(type: .userName), limit: 1_024, from: id)?.text ?? "")
    account.name = name.isEmpty ? existing.name : name
    if let access = request.getField(type: .userAccess)?.getUInt64() {
      account.access = Self.access(access)
      guard account.access.isSubset(of: session.access) else {
        self.replyError(to: request, in: id, "You can't give an account access you don't have.")
        return
      }
    }
    switch request.getField(type: .userPassword) {
    case nil:
      account.password = nil
    case let field? where field.data == [0]:
      // A single zero byte leaves the password as it was.
      break
    case let field?:
      let password = HotlineServerText.deobfuscated(field) ?? ""
      // Nor a password, as guests are whoever comes without one.
      if existing.isGuests, !password.isEmpty {
        self.replyError(to: request, in: id, AccountFailure.guestsHaveNoLogin.localizedDescription)
        return
      }
      guard let hash = await self.hashForAccount(password, replying: request, in: id) else {
        return
      }
      account.password = hash
    }

    if existing.managesAccounts, !account.managesAccounts, await self.isLastAccountManager(existing) {
      self.replyError(to: request, in: id, AccountFailure.lastAccountManager.localizedDescription)
      return
    }
    guard !Self.needsPassword(account) else {
      self.replyError(to: request, in: id, AccountFailure.needsPassword.localizedDescription)
      return
    }
    do {
      try await self.database.update(account, login: login)
    } catch HotlineServerDatabase.Failure.accountExists {
      self.replyError(to: request, in: id, "There's already an account called \(newLogin).")
      return
    } catch {
      self.replyError(to: request, in: id, "The account couldn't be saved.")
      return
    }
    self.reply(to: request, in: id)
    self.noteAccount(.accountChanged, account.login, was: existing.login, by: session)
    self.applyAccountChange(from: existing, to: account)
  }

  func deleteAccount(_ request: HotlineTransaction, from id: Int) async {
    await self.accountChanges.take(isolation: self) {
      await self.deleteAccountNow(request, from: id)
    }
  }

  private func deleteAccountNow(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard session.access.contains(.canDeleteUsers) else {
      self.replyError(to: request, in: id, "You can't delete accounts on this server.")
      return
    }
    let login = HotlineServerText.deobfuscated(request.getField(type: .userLogin)) ?? ""
    guard let account = try? await self.database.account(login: login) else {
      self.replyError(to: request, in: id, "There's no account called \(HotlineServerText.name(login)).")
      return
    }
    guard account.access.isSubset(of: session.access) else {
      self.replyError(to: request, in: id, "You can't delete an account that can do more than you can.")
      return
    }
    if account.isGuests {
      self.replyError(to: request, in: id, AccountFailure.guestsStay.localizedDescription)
      return
    }
    if account.managesAccounts, await self.isLastAccountManager(account) {
      self.replyError(to: request, in: id, "That's the last account that can manage accounts, so it can't be deleted.")
      return
    }
    do {
      try await self.database.deleteAccount(login: login)
    } catch {
      self.replyError(to: request, in: id, "The account couldn't be deleted.")
      return
    }
    self.reply(to: request, in: id)
    self.noteAccount(.accountDeleted, account.login, by: session)
    self.eventSink.yield(.accountsChanged)
    await self.endSessions(of: account)
  }

  // MARK: - Accounts, Saved All at Once

  /// The most changes saved at once: more than anyone makes in one go, while keeping how many
  /// passwords one save can have worked out to seconds' worth.
  static let maxAccountEdits = 100

  /// One change from a classic admin window, with any password it sets worked out.
  private enum AccountEdit {
    case delete(login: String)
    /// To the account that had `login`, which can be given another. Its password is left as it
    /// was for nil, or else removed or replaced.
    case change(login: String, newLogin: String, name: String, access: HotlineUserAccessOptions?, password: HotlineServerPassword??)
    case create(login: String, name: String, access: HotlineUserAccessOptions, password: HotlineServerPassword?)
  }

  /// What saving a change did, for what's done once it's saved.
  private enum AccountSaved {
    case created(HotlineServerAccount)
    case changed(from: HotlineServerAccount, to: HotlineServerAccount)
    case deleted(HotlineServerAccount)
  }

  /// Why changes to accounts can't be saved, as whoever sent them is told.
  private struct AccountRefusal: Error {
    let message: String
  }

  /// 349: every change made in a classic admin window, saved at once, as a list of accounts, each
  /// its own little list of fields, as they're listed. One with only the login an account had, in
  /// its data field, deletes it; one with that and more changes it, its login too; and one without
  /// it makes a new one. Each is checked as it would be on its own, one after another, and they're
  /// saved all together, or, if any can't be, none are, where classic servers save as far as they
  /// get.
  func saveAccounts(_ request: HotlineTransaction, from id: Int) async {
    await self.accountChanges.take(isolation: self) {
      await self.saveAccountsNow(request, from: id)
    }
  }

  private func saveAccountsNow(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    let records = request.getFieldList(type: .data)
    guard records.count <= Self.maxAccountEdits else {
      self.replyError(to: request, in: id, "That's more changes than can be saved at once.")
      return
    }
    var edits: [AccountEdit] = []
    for record in records {
      let fields = HotlineTransaction.fields(in: record.data)
      func field(_ type: HotlineTransactionFieldType) -> HotlineTransactionField? {
        fields.first { $0.type == type }
      }
      let had = field(.data).flatMap { HotlineServerText.deobfuscated($0) }.flatMap { $0.isEmpty ? nil : $0 }
      // With neither a login nor a name, only the login it had, it's deleted.
      guard field(.userLogin)?.data.isEmpty == false || field(.userName)?.data.isEmpty == false else {
        guard let had else {
          self.replyError(to: request, in: id, "A change was sent without the account it's for.")
          return
        }
        guard session.access.contains(.canDeleteUsers) else {
          self.replyError(to: request, in: id, "You can't delete accounts on this server.")
          return
        }
        edits.append(.delete(login: had))
        continue
      }
      // Checked before any password's worked out, so no one who can't is kept waiting for it.
      guard session.access.contains(had == nil ? .canCreateUsers : .canModifyUsers) else {
        self.replyError(to: request, in: id, had == nil ? "You can't make accounts on this server." : "You can't change accounts on this server.")
        return
      }
      let login = HotlineServerText.name(field(.userLogin).flatMap { HotlineServerText.deobfuscated($0) } ?? "")
      guard !login.isEmpty else {
        self.replyError(to: request, in: id, "An account needs a login.")
        return
      }
      let name = HotlineServerText.name(self.said(field(.userName), limit: 1_024, from: id)?.text ?? "")
      let access = field(.userAccess)?.getUInt64().map(Self.access)
      guard let had else {
        guard let hash = await self.hashForAccount(field(.userPassword).flatMap { HotlineServerText.deobfuscated($0) } ?? "", replying: request, in: id) else {
          return
        }
        edits.append(.create(login: login, name: name, access: access ?? [], password: hash))
        continue
      }
      // As a change on its own: none removes the password, and a single zero byte leaves it.
      var password: HotlineServerPassword??
      switch field(.userPassword) {
      case nil:
        password = .some(nil)
      case let sent? where sent.data == [0]:
        password = nil
      case let sent?:
        guard let hash = await self.hashForAccount(HotlineServerText.deobfuscated(sent) ?? "", replying: request, in: id) else {
          return
        }
        password = .some(hash)
      }
      edits.append(.change(login: had, newLogin: login, name: name, access: access, password: password))
    }

    let planned: (changes: [HotlineServerDatabase.AccountChange], saved: [AccountSaved])
    do {
      let accounts = try await self.database.accounts()
      planned = try Self.plan(edits, on: accounts, by: session.access)
    } catch let refusal as AccountRefusal {
      self.replyError(to: request, in: id, refusal.message)
      return
    } catch {
      self.replyError(to: request, in: id, "The accounts couldn't be saved.")
      return
    }
    do {
      try await self.database.apply(planned.changes)
    } catch {
      self.replyError(to: request, in: id, "The accounts couldn't be saved.")
      return
    }
    self.reply(to: request, in: id)
    for saved in planned.saved {
      switch saved {
      case .created(let account):
        self.noteAccount(.accountCreated, account.login, by: session)
      case .changed(let old, let new):
        self.noteAccount(.accountChanged, new.login, was: old.login, by: session)
        self.applyAccountChange(from: old, to: new)
      case .deleted(let account):
        self.noteAccount(.accountDeleted, account.login, by: session)
        await self.endSessions(of: account)
      }
    }
    if !planned.saved.isEmpty {
      self.eventSink.yield(.accountsChanged)
    }
  }

  /// What `edits` come to, made one after another to `accounts`, by someone who can do `access`,
  /// each checked as it would be sent on its own: the changes to save, and what each does. Throws
  /// why, for the first that can't be made, and then none are.
  private static func plan(_ edits: [AccountEdit], on accounts: [HotlineServerAccount], by access: HotlineUserAccessOptions) throws -> (changes: [HotlineServerDatabase.AccountChange], saved: [AccountSaved]) {
    var state = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var changes: [HotlineServerDatabase.AccountChange] = []
    var saved: [AccountSaved] = []
    func isLastManager(_ account: HotlineServerAccount) -> Bool {
      let managers = state.values.filter(\.managesAccounts)
      return managers.count <= 1 && managers.first?.id == account.id
    }
    for edit in edits {
      switch edit {
      case .delete(let login):
        guard let account = state[HotlineServerAccount.key(for: login)] else {
          throw AccountRefusal(message: "There's no account called \(HotlineServerText.name(login)).")
        }
        guard account.access.isSubset(of: access) else {
          throw AccountRefusal(message: "You can't delete an account that can do more than you can.")
        }
        guard !account.isGuests else {
          throw AccountRefusal(message: AccountFailure.guestsStay.localizedDescription)
        }
        guard !(account.managesAccounts && isLastManager(account)) else {
          throw AccountRefusal(message: "That's the last account that can manage accounts, so it can't be deleted.")
        }
        state[account.id] = nil
        changes.append(.delete(login: account.login))
        saved.append(.deleted(account))

      case .change(let login, let newLogin, let name, let newAccess, let password):
        guard let existing = state[HotlineServerAccount.key(for: login)] else {
          throw AccountRefusal(message: "There's no account called \(HotlineServerText.name(login)).")
        }
        // No one can change an account that can do more than they can, or give it more than that.
        guard existing.access.isSubset(of: access) else {
          throw AccountRefusal(message: "You can't change an account that can do more than you can.")
        }
        // Guests have no login of their own, nor a password.
        let givesPassword = if case .some(.some) = password { true } else { false }
        if existing.isGuests, HotlineServerAccount.key(for: newLogin) != existing.id || givesPassword {
          throw AccountRefusal(message: AccountFailure.guestsHaveNoLogin.localizedDescription)
        }
        var account = existing
        account.login = newLogin
        account.name = name.isEmpty ? existing.name : name
        if let newAccess {
          guard newAccess.isSubset(of: access) else {
            throw AccountRefusal(message: "You can't give an account access you don't have.")
          }
          account.access = newAccess
        }
        if let password {
          account.password = password
        }
        if existing.managesAccounts, !account.managesAccounts, isLastManager(existing) {
          throw AccountRefusal(message: AccountFailure.lastAccountManager.localizedDescription)
        }
        guard !Self.needsPassword(account) else {
          throw AccountRefusal(message: AccountFailure.needsPassword.localizedDescription)
        }
        guard account.id == existing.id || state[account.id] == nil else {
          throw AccountRefusal(message: "There's already an account called \(newLogin).")
        }
        state[existing.id] = nil
        state[account.id] = account
        changes.append(.update(account, login: existing.login))
        saved.append(.changed(from: existing, to: account))

      case .create(let login, let name, let newAccess, let password):
        guard state.count < Self.maxAccounts else {
          throw AccountRefusal(message: AccountFailure.tooManyAccounts.localizedDescription)
        }
        guard newAccess.isSubset(of: access) else {
          throw AccountRefusal(message: "You can't give an account access you don't have.")
        }
        let account = HotlineServerAccount(login: login, name: name.isEmpty ? login : name, access: newAccess, password: password)
        guard !Self.needsPassword(account) else {
          throw AccountRefusal(message: AccountFailure.needsPassword.localizedDescription)
        }
        guard state[account.id] == nil else {
          throw AccountRefusal(message: "There's already an account called \(login).")
        }
        state[account.id] = account
        changes.append(.insert(account))
        saved.append(.created(account))
      }
    }
    return (changes, saved)
  }

  /// Notes an account was made, changed or deleted, by someone on the server, or the host for nil.
  ///
  /// - Parameter old: Its login before, if a change gave it a new one.
  func noteAccount(_ kind: HotlineServerActivity.Kind, _ login: String, was old: String? = nil, by admin: Session?) {
    self.activity.note(HotlineServerActivity(
      kind: kind, visitor: HotlineServerVisitor.account(login), login: login, detail: old ?? login,
      actor: admin?.visitor ?? HotlineServerVisitor.host, actorName: admin?.name
    ))
  }

  // MARK: - Accounts, From the App

  /// Saves an account the server's host made or changed, as `login` before the change, or nil for
  /// a new one. Throws `accountExists` for a login that's taken, and `lastAccountManager` for a
  /// change that would leave no account able to manage accounts.
  public func save(_ account: HotlineServerAccount, replacing login: String?) async throws {
    try await self.accountChanges.take(isolation: self) {
      try await self.saveNow(account, replacing: login)
    }
  }

  private func saveNow(_ account: HotlineServerAccount, replacing login: String?) async throws {
    var account = account
    account.login = HotlineServerText.name(account.login)
    account.name = HotlineServerText.name(account.name)
    guard !account.login.isEmpty else {
      throw AccountFailure.noLogin
    }
    guard !Self.needsPassword(account) else {
      throw AccountFailure.needsPassword
    }
    if let login {
      guard let existing = try await self.database.account(login: login) else {
        throw HotlineServerDatabase.Failure.noSuchAccount(login)
      }
      if existing.isGuests, !account.isGuests || account.password != nil && account.password != existing.password {
        throw AccountFailure.guestsHaveNoLogin
      }
      if existing.managesAccounts, !account.managesAccounts, await self.isLastAccountManager(existing) {
        throw AccountFailure.lastAccountManager
      }
      try await self.database.update(account, login: login)
      self.noteAccount(.accountChanged, account.login, was: existing.login, by: nil)
      self.applyAccountChange(from: existing, to: account)
    } else {
      guard try await self.database.countAccounts() < Self.maxAccounts else {
        throw AccountFailure.tooManyAccounts
      }
      try await self.database.insert(account)
      self.noteAccount(.accountCreated, account.login, by: nil)
      self.eventSink.yield(.accountsChanged)
    }
    await self.writeActivity()
  }

  /// Deletes an account the server's host chose. Throws `lastAccountManager` for the last one
  /// that can manage accounts.
  public func deleteAccount(login: String) async throws {
    try await self.accountChanges.take(isolation: self) {
      try await self.deleteAccountNow(login: login)
    }
  }

  private func deleteAccountNow(login: String) async throws {
    guard let account = try await self.database.account(login: login) else {
      throw HotlineServerDatabase.Failure.noSuchAccount(login)
    }
    if account.isGuests {
      throw AccountFailure.guestsStay
    }
    if account.managesAccounts, await self.isLastAccountManager(account) {
      throw AccountFailure.lastAccountManager
    }
    try await self.database.deleteAccount(login: login)
    self.noteAccount(.accountDeleted, account.login, by: nil)
    self.eventSink.yield(.accountsChanged)
    await self.endSessions(of: account)
    await self.writeActivity()
  }

  /// The most accounts a server keeps, which is still a list that goes out in one reply.
  static let maxAccounts = 10_000

  /// Disconnects everyone logged in with an account that's been deleted, who'd otherwise keep
  /// everything it let them do. The host's own Hotline isn't, as it doesn't need an account.
  private func endSessions(of account: HotlineServerAccount) async {
    for session in Array(self.sessions.values) where !session.isHost && session.login.map(HotlineServerAccount.key) == account.id {
      var notice = self.newTransaction(.disconnectMessage)
      notice.setFieldText(type: .data, val: "Your account was deleted.", encoding: session.textEncoding)
      session.connection.send(notice)
      self.activity.note(self.entry(.disconnected, about: session, detail: HotlineServerActivity.Reason.accountDeleted.rawValue))
      await self.end(session.connection.id, closeAtOnce: false)
    }
  }

  public enum AccountFailure: LocalizedError {
    /// It would leave no account that can manage accounts.
    case lastAccountManager
    /// An account needs a login.
    case noLogin
    /// It's longer than `HotlineServerPassword.maximumLength`.
    case passwordTooLong
    /// There are as many accounts as a server keeps, `maxAccounts`.
    case tooManyAccounts
    /// It can see or change accounts, and has no password, which would let anyone do that.
    case needsPassword
    /// It's the guest account, which says what guests can do, so there's always one. Guests are
    /// kept out with the server's own switch instead, `allowsGuests`.
    case guestsStay
    /// It's the guest account, which can't be given a login or a password, as guests are whoever
    /// comes without one.
    case guestsHaveNoLogin

    public var errorDescription: String? {
      switch self {
      case .lastAccountManager: "That would leave no account that can manage accounts."
      case .noLogin: "An account needs a login."
      case .passwordTooLong: "Passwords can be up to \(HotlineServerPassword.maximumLength) characters."
      case .tooManyAccounts: "This server has as many accounts as it can keep."
      case .needsPassword: "An account that can see or change accounts needs a password."
      case .guestsStay: "Guests can't be deleted. To keep them out, turn off Allow guests in the server's settings."
      case .guestsHaveNoLogin: "Guests can't be given a login or a password."
      }
    }
  }

  /// Whether an account would let anyone in as it with no password, to see or change accounts:
  /// to list every login to guess at, make accounts that outlast it, delete them, or take them
  /// over. Its host never needs one, on this Mac.
  static func needsPassword(_ account: HotlineServerAccount) -> Bool {
    !account.access.isDisjoint(with: Self.accountAccess) && account.password == nil
  }

  /// What can be done with accounts: making, deleting, reading and changing them.
  static let accountAccess: HotlineUserAccessOptions = [.canCreateUsers, .canDeleteUsers, .canOpenUsers, .canModifyUsers]

  /// Access as accounts can have it: only what there is, whatever else a client sets.
  static func access(_ bits: UInt64) -> HotlineUserAccessOptions {
    HotlineUserAccessOptions(rawValue: bits).intersection(.admin)
  }

  /// The hash of a password a client gave an account, worked out on the server's threads for
  /// hashing: nil for no password, or, replying with why, nothing when it's too long, or too many
  /// are being worked out already.
  private func hashForAccount(_ password: String, replying request: HotlineTransaction, in id: Int) async -> HotlineServerPassword?? {
    guard !password.isEmpty else {
      return .some(nil)
    }
    guard password.utf8.count <= HotlineServerPassword.maximumLength else {
      self.replyError(to: request, in: id, "Passwords can be up to \(HotlineServerPassword.maximumLength) characters.")
      return nil
    }
    guard let hash = await HotlineServerWork.hash({ HotlineServerPassword(password) }) else {
      self.replyError(to: request, in: id, "The server is busy. Try again in a moment.")
      return nil
    }
    return .some(hash)
  }

  // MARK: -

  private func isLastAccountManager(_ account: HotlineServerAccount) async -> Bool {
    let managers = ((try? await self.database.accounts()) ?? []).filter(\.managesAccounts)
    return managers.count <= 1 && managers.first?.id == account.id
  }

  /// Brings everyone logged in with an account up to date with its changes: what they can do, and
  /// how they show.
  private func applyAccountChange(from old: HotlineServerAccount, to new: HotlineServerAccount) {
    for session in self.sessions.values where !session.isHost && session.login.map(HotlineServerAccount.key) == old.id {
      let id = session.connection.id
      let before = session.flags
      self.sessions[id]?.login = new.login
      self.sessions[id]?.access = new.access
      if !new.access.contains(.canUseAnyName) {
        self.sessions[id]?.name = new.name
      }
      guard let updated = self.sessions[id], updated.stage == .active else {
        continue
      }
      var access = self.newTransaction(.userAccess)
      access.setFieldUInt64(type: .userAccess, val: new.access.rawValue)
      self.send(access, to: updated)
      if before != updated.flags || session.name != updated.name {
        self.announceChange(of: id)
      }
    }
    self.eventSink.yield(.accountsChanged)
  }

  /// An account as a list of accounts has it: its own little list of fields.
  static func record(of account: HotlineServerAccount, encoding: HotlineTextEncoding) -> Data {
    var fields = [
      HotlineTransactionField(type: .userName, text: account.name, encoding: encoding),
      HotlineServerText.obfuscatedField(.userLogin, account.login, encoding: encoding),
      HotlineTransactionField(type: .userAccess, val: account.access.rawValue),
    ]
    if account.password != nil {
      fields.append(HotlineServerText.obfuscatedField(.userPassword, "x", encoding: encoding))
    }
    var data = Data()
    data.append(UInt16(fields.count), endian: .big)
    for field in fields {
      data.append(field.type.rawValue, endian: .big)
      data.append(field.dataSize, endian: .big)
      data.append(contentsOf: field.data)
    }
    return data
  }
}
#endif
