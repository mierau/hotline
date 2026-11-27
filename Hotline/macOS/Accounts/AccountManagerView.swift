import SwiftUI

let DEFAULT_ACCOUNT_NAME = "Untitled Account"

struct AccountManagerView: View {
  /// Where the accounts are: a server over the network, or the one this Mac hosts.
  @Environment(\.accountManager) private var manager
  @Environment(\.dismiss) private var dismiss
  
  @State private var accounts: [HotlineAccount] = []
  @State private var selection: HotlineAccount?
  @State private var loading: Bool = true
  
  @State private var creatorShown: Bool = false
  @State private var deleteConfirm: Bool = false
  @State private var accountToEdit: HotlineAccount? = nil
  @State private var accountToDelete: HotlineAccount? = nil
  /// Guests being let in or kept out, which is asked about first, saying what that means.
  @State private var guestsChange: AccountGuestsChange?
  /// Whether that's being asked now.
  @State private var askingAboutGuests = false
  /// Why guests couldn't be let in or kept out, as the server said.
  @State private var guestsFailure: String?
  @Environment(\.headerDrawsGlass) private var drawsGlass
  
  private func newAccount() {
    self.creatorShown = true
  }
  
  private func editAccount(_ account: HotlineAccount) {
    // Always get the latest version from the array to avoid stale data
    if let currentAccount = self.accounts.first(where: { $0.id == account.id }) {
      self.accountToEdit = currentAccount
    }
  }
  
  private func deleteAccount(_ account: HotlineAccount) {
    self.accountToDelete = account
    self.deleteConfirm = true
  }
  
  var body: some View {
    VStack(spacing: 8) {
      self.header
        .padding(.horizontal, 16)
        .padding(.top, 20)
      
      self.accountList

      // Under the accounts, as guests aren't one of them.
      if !self.loading {
        self.guestsCard
          .padding(.horizontal, 10)
          .padding(.bottom, 10)
      }
//        .overlay {
//          if self.loading {
//            ProgressView()
//              .progressViewStyle(.linear)
//              .controlSize(.extraLarge)
//              .frame(width: 100)
//          }
//        }
    }
    .environment(\.defaultMinListRowHeight, 34)
    .listStyle(.inset)
    .alternatingRowBackgrounds(.enabled)
    .task {
      if self.loading {
        do {
          guard let manager = self.manager else {
            throw HotlineClientError.notConnected
          }
          self.accounts = try await manager.getAccounts()
        }
        catch {
          self.dismiss()
        }
        
        self.loading = false
      }
    }
    .toolbar {
      if self.loading {
        ToolbarItem {
          ProgressView()
            .controlSize(.small)
        }
      }
      
      ToolbarItem(placement: .confirmationAction) {
        Button {
          self.dismiss()
        } label: {
          Text("OK")
        }
      }
    }
  }
  
  /// How many there are, once they've come, guests apart, as they're no one's account.
  private var summary: Text {
    guard !self.loading else {
      return Text("Loading accounts…")
    }
    return Text("^[\(self.people.count) account](inflect: true)")
  }

  /// Guests' account, which says what they can do: always there on your own server, and on a
  /// classic server, there while guests can come in, as deleting it is how they're kept out.
  private var guests: HotlineAccount? {
    self.accounts.first(where: Self.isGuests)
  }

  /// Everyone's accounts, without guests'.
  private var people: [HotlineAccount] {
    self.accounts.filter { !Self.isGuests($0) }
  }

  /// Whether an account is the guest account, which isn't anyone's, but what guests can do.
  static func isGuests(_ account: HotlineAccount) -> Bool {
    account.persisted && HotlineServerAccount.key(for: account.login) == HotlineServerAccount.key(for: HotlineServer.guestLogin)
  }

  /// Whether guests can come in: the server's own switch, where it has one, as your own server
  /// does, or else whether it has a guest account, which on a classic server is made to let them
  /// in, and deleted to keep them out. Either way, it's asked about first.
  private var guestsAllowed: Binding<Bool> {
    Binding {
      if let switching = self.manager as? any GuestSwitching {
        return switching.allowsGuests
      }
      return self.guests != nil
    } set: { allowed in
      self.guestsChange = AccountGuestsChange(allowing: allowed, hasSwitch: self.manager is any GuestSwitching)
      self.askingAboutGuests = true
    }
  }

  /// Lets guests in or keeps them out, once that's been confirmed.
  private func apply(_ change: AccountGuestsChange) async {
    if let switching = self.manager as? any GuestSwitching {
      switching.allowsGuests = change.allowing
    } else if change.allowing {
      await self.makeGuests()
    } else {
      await self.deleteGuests()
    }
  }

  /// Whether guests can be let in or kept out from here: always on your own server, and on a
  /// classic server by whoever can make their account, or delete it.
  private var canSwitchGuests: Bool {
    if self.manager is any GuestSwitching {
      return true
    }
    let access = self.manager?.access ?? []
    return access.contains(self.guests == nil ? .canCreateUsers : .canDeleteUsers)
  }

  /// Lets guests onto a classic server, with an account that can do what new ones can.
  private func makeGuests() async {
    guard let manager = self.manager else {
      return
    }
    let access = HotlineUserAccessOptions.defaultAccess
    do {
      try await manager.createUser(name: "Guest", login: "guest", password: nil, access: access.rawValue)
    } catch {
      self.guestsFailure = Self.reason(for: error) ?? "Guests couldn't be let in."
      return
    }
    var made = HotlineAccount("Guest", "guest", access)
    made.persisted = true
    self.accounts.append(made)
  }

  /// Keeps guests out of a classic server, as they're kept out there, by deleting their account.
  private func deleteGuests() async {
    guard let manager = self.manager, let guests = self.guests else {
      return
    }
    do {
      try await manager.deleteUser(login: guests.login)
    } catch {
      self.guestsFailure = Self.reason(for: error) ?? "Guests couldn't be kept out."
      return
    }
    self.accounts.removeAll { $0.id == guests.id }
  }

  /// Why the server wouldn't, as it said, when it did.
  private static func reason(for error: any Error) -> String? {
    if case HotlineClientError.serverError(_, let message?) = error, !message.isEmpty {
      return message
    }
    return (error as? HotlineServer.AccountFailure)?.localizedDescription
  }

  /// Guests, under the accounts, with their switch, and a button to choose what they can do.
  private var guestsCard: some View {
    AccountGuestsCard(allowed: self.guestsAllowed, canSwitch: self.canSwitchGuests, canEdit: self.guests != nil) {
      if let guests = self.guests {
        self.editAccount(guests)
      }
    }
    .alert(self.guestsChange?.title ?? "", isPresented: self.$askingAboutGuests, presenting: self.guestsChange) { change in
      Button(change.confirm, role: change.isDestructive ? .destructive : nil) {
        Task {
          await self.apply(change)
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: { change in
      Text(change.message)
    }
    .alert("Guests couldn't be changed", isPresented: Binding {
      self.guestsFailure != nil
    } set: { shown in
      if !shown {
        self.guestsFailure = nil
      }
    }) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(self.guestsFailure ?? "")
    }
  }
  
  /// What the sheet's for, and how many there are, with what can be done to them across from it, as
  /// a toolbar has it: the selected one's, edited or deleted, together in one piece, as they're both
  /// for it, in the text's color, as a toolbar's symbols are, and last, at the edge, a new one, in
  /// glass of its own in the accent, as a default button is.
  private var header: some View {
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Accounts")
          .font(.headline)
        self.summary
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      
      Spacer(minLength: 0)
      
      // Drawn together, as glass can't show the glass beside it.
      if self.drawsGlass {
        GlassEffectContainer(spacing: GlassHeaderButtonStyle.spacing) {
          self.headerButtons
        }
      } else {
        self.headerButtons
      }
    }
  }

  /// The selected one's buttons, edit and delete, joined, and a new one's.
  private var headerButtons: some View {
    HStack(spacing: GlassHeaderButtonStyle.spacing) {
      HStack(spacing: 0) {
        Button {
          if let account = self.selection {
            self.editAccount(account)
          }
        } label: {
          Image(systemName: "pencil")
        }
        .buttonStyle(GlassHeaderButtonStyle(joined: true))
        .help("Edit Account")
        
        Button {
          if let account = self.selection {
            self.deleteAccount(account)
          }
        } label: {
          Image(systemName: "trash")
        }
        .buttonStyle(GlassHeaderButtonStyle(joined: true))
        .help("Delete Account")
      }
      .disabled(self.selection == nil)
      .padding(.horizontal, GlassHeaderButtonStyle.joinedInset)
      .glassHeaderJoined()
      
      Button {
        self.newAccount()
      } label: {
        Image(systemName: "plus")
      }
      .buttonStyle(GlassHeaderButtonStyle(prominent: true))
      .help("New Account")
    }
  }
  
  private var accountList: some View {
    List(self.people, id: \.self, selection: self.$selection) { account in
      HStack(spacing: 5) {
        Image(account.access.contains(.canDisconnectUsers) ? "User Admin" : "User")
          .frame(width: 16, height: 16)
          .opacity((account.access.rawValue == 0) ? 0.5 : 1.0)
        Text(account.name)
          .foregroundStyle(account.access.contains(.canDisconnectUsers) ? Color.hotlineRed : ((account.access.rawValue == 0) ? Color.secondary : Color.primary))
        
        Spacer()
        
        Text(account.login)
          .lineLimit(1)
          .foregroundStyle(.secondary)
      }
      // Its login in from the row's right edge, about as far as its icon is from its left.
      .padding(.trailing, 4)
    }
    .contextMenu(forSelectionType: HotlineAccount.self) { items in
      Button {
        if let item = items.first {
          self.editAccount(item)
        }
      } label: {
        Label("Edit Account...", systemImage: "pencil")
      }
      .disabled(items.isEmpty)
      
      Divider()
      
      Button(role: .destructive) {
        if let item = items.first {
          self.deleteAccount(item)
        }
      } label: {
        Label("Delete Account...", systemImage: "trash")
      }
      .disabled(items.isEmpty)
    } primaryAction: { items in
      if let account = items.first {
        self.editAccount(account)
      }
    }
    .alert("Are you sure you want to delete the \"\(self.accountToDelete?.name ?? "unknown")\" account?", isPresented: self.$deleteConfirm, actions: {
      Button("Delete", role: .destructive) {
        guard let account = self.accountToDelete else {
          return
        }
        
        self.accountToDelete = nil
        
        Task {
          self.selection = nil
          
          if account.persisted {
            do {
              try await self.manager?.deleteUser(login: account.login)
            }
            catch {
              // The server didn't delete it, so it stays.
              return
            }
          }
          
          self.accounts = self.accounts.filter { $0.id != account.id }
          self.deleteConfirm = false
        }
      }
    }, message: {
      Text("You cannot undo this action.")
    })
    .sheet(item: self.$accountToEdit) { account in
      AccountDetailsView(account: account) { editedAccount in
        if let i = self.accounts.firstIndex(of: editedAccount) {
          self.accounts.remove(at: i)
          self.accounts.insert(editedAccount, at: i)
        }
        self.accounts.sort { $0.name < $1.name }
        self.selection = editedAccount
        self.accountToEdit = nil
      }
      .id(account.id)
      .environment(\.accountManager, self.manager)
      .frame(width: 480)
      .frame(minHeight: 300, idealHeight: 400)
      .presentationSizing(.fitted)
    }
    .sheet(isPresented: self.$creatorShown) {
      AccountDetailsView { newAccount in
        self.accounts.append(newAccount)
        self.accounts.sort { $0.name < $1.name }
        self.selection = newAccount
      }
      .environment(\.accountManager, self.manager)
      .frame(width: 480)
      .frame(minHeight: 300, idealHeight: 400)
      .presentationSizing(.fitted)
    }
  }
}

// MARK: - Header Buttons

/// A symbol's button in a sheet's header, as Accounts and Banned have them, and as a toolbar's are
/// from macOS 26: round Liquid Glass that gives as it's clicked, in the text's color, and faint
/// when it can't be clicked. Prominent, it's glass in the accent, or a server's theme's, with a
/// white symbol, as a default button is. Joined with the buttons beside it, it's the symbol alone,
/// on the one piece of glass that `glassHeaderJoined()` puts behind them all.
///
/// Joined buttons don't each have glass of their own, joined with `glassEffectUnion`, as each one's
/// glass that gives as it's clicked then takes clicks across the whole piece, and the last one's
/// gets them all.
struct GlassHeaderButtonStyle: ButtonStyle {
  /// How big each button is, across and down.
  static let size: CGFloat = 32
  /// How wide each joined button is, wider than it's tall, so its symbol has room from the next
  /// one's, and with `joinedInset`, from the rounded ends of their glass.
  static let joinedWidth: CGFloat = 36
  /// The room between joined buttons and the ends of their glass.
  static let joinedInset: CGFloat = 2
  /// The room between a button on its own and the buttons joined beside it.
  static let spacing: CGFloat = 8

  var prominent = false
  var joined = false

  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.serverTheme) private var theme
  @Environment(\.headerDrawsGlass) private var drawsGlass

  init(prominent: Bool = false) {
    self.prominent = prominent
  }

  init(joined: Bool) {
    self.joined = joined
  }

  /// The accent, as the server's theme has it, or the system's.
  private var accent: Color {
    self.theme?.accent.map { Color(nsColor: $0) } ?? .accentColor
  }

  @ViewBuilder
  func makeBody(configuration: Configuration) -> some View {
    // Plain when it can't be clicked, as glassProminent is.
    let tinted = self.prominent && self.isEnabled
    let label = configuration.label
      // A prominent one's symbol bigger, as a plus is thinner than a pencil or a trash can.
      .font(.system(size: self.prominent ? 17 : 14, weight: tinted ? .semibold : .medium))
      .foregroundStyle(tinted ? AnyShapeStyle(.white) : self.isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
      .frame(width: self.joined ? Self.joinedWidth : Self.size, height: Self.size)
      .contentShape(.capsule)
    if self.joined {
      // On its group's glass, so it shows it's clicked itself.
      label
        .opacity(configuration.isPressed ? 0.5 : 1)
    }
    else if self.drawsGlass {
      // Giving as it's clicked only when it can be.
      label.glassEffect(tinted ? .regular.tint(self.accent).interactive() : self.isEnabled ? .regular.interactive() : .regular, in: .capsule)
    }
    else {
      label.background(tinted ? AnyShapeStyle(self.accent) : AnyShapeStyle(.fill.tertiary), in: .capsule)
    }
  }
}

extension View {
  /// Buttons joined into one piece: one capsule of glass behind them all.
  func glassHeaderJoined() -> some View {
    self.headerGlass(in: .capsule)
  }

  /// Liquid Glass, or where it can't be drawn, as in pictures taken offscreen, a fill like it.
  func headerGlass(in shape: some InsettableShape) -> some View {
    self.modifier(HeaderGlass(shape: shape))
  }
}

/// Liquid Glass, or a fill like it where glass can't be drawn.
struct HeaderGlass<S: InsettableShape>: ViewModifier {
  let shape: S
  @Environment(\.headerDrawsGlass) private var drawsGlass

  func body(content: Content) -> some View {
    if self.drawsGlass {
      content.glassEffect(.regular, in: self.shape)
    } else {
      content
        .background(.fill.quaternary, in: self.shape)
        .overlay(self.shape.strokeBorder(.separator))
    }
  }
}

// MARK: - Where Accounts Are Managed

/// Where the account screens manage accounts: a server over the network, through the client's
/// admin requests, or the server this Mac hosts, directly.
@MainActor
protocol AccountManaging: AnyObject {
  /// What whoever's managing them can do, or nil before it's known.
  var access: HotlineUserAccessOptions? { get }
  func getAccounts() async throws -> [HotlineAccount]
  func createUser(name: String, login: String, password: String?, access: UInt64) async throws
  /// - Parameter password: Nil to leave it as it is, empty to remove it, or a new one.
  func setUser(name: String, login: String, newLogin: String?, password: String?, access: UInt64) async throws
  func deleteUser(login: String) async throws
}

/// Where guests are let in or kept out with a switch of their own, as on the server this Mac
/// hosts, rather than by whether there's a guest account, as on classic servers. Its guest
/// account is always there, saying what guests can do.
@MainActor
protocol GuestSwitching: AccountManaging {
  var allowsGuests: Bool { get set }
}

extension HotlineState: AccountManaging {}

/// Letting guests in or keeping them out, which the account screens ask about first, saying what
/// that means: on your own server, its switch for them, and on a classic server, making or deleting
/// the guest account, which is how guests come and go there.
struct AccountGuestsChange: Equatable {
  /// Whether guests are being let in, or else kept out.
  let allowing: Bool
  /// Whether the server has a switch for guests, as your own does, rather than letting them in by
  /// having a guest account, as classic servers do.
  let hasSwitch: Bool

  var title: String {
    self.allowing ? "Allow guests?" : "Turn off guests?"
  }

  var message: String {
    switch (self.allowing, self.hasSwitch) {
    case (true, true):
      "People will be able to connect without an account, and do what you've chosen for guests."
    case (false, true):
      "Only people with accounts will be able to connect. Guests already connected can stay until they leave."
    case (true, false):
      "People will be able to connect without an account. This makes a guest account, which can do what new accounts can until you change it."
    case (false, false):
      "Only people with accounts will be able to connect. This deletes the guest account, so what guests can do starts over if you allow them again."
    }
  }

  /// What confirms it.
  var confirm: String {
    self.allowing ? "Allow Guests" : "Turn Off"
  }

  /// Whether confirming it is red: keeping guests out, as it turns people away, as your server's
  /// own Turn Off is, and on a classic server deletes the guest account.
  var isDestructive: Bool {
    !self.allowing
  }
}

/// Guests, under the accounts, as they're not anyone's account, on glass of their own: whether
/// they can come in, said as Audience's switch for them says it, and Edit…, to choose what they
/// can do.
private struct AccountGuestsCard: View {
  @Binding var allowed: Bool
  /// Whether whoever's managing accounts can let guests in or keep them out.
  let canSwitch: Bool
  /// Whether there's a guest account to change, as there isn't on a classic server keeping them out.
  let canEdit: Bool
  let edit: () -> Void

  var body: some View {
    // Its two faces and name lined up with the accounts' faces and names above.
    HStack(spacing: 5) {
      Image("Section Users")
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text("Allow guests")
        Text("People can connect without an account.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      HStack(spacing: 10) {
        // Said, as a symbol here would read as one for the switch beside it.
        Button("Edit…", action: self.edit)
          .buttonStyle(.bordered)
          .buttonBorderShape(.capsule)
          .help("Choose What Guests Can Do")
          .accessibilityLabel("Edit Guests")
          .disabled(!self.canEdit)
        Toggle("Allow guests", isOn: self.$allowed)
          .toggleStyle(.switch)
          .labelsHidden()
          .disabled(!self.canSwitch)
      }
    }
    .padding(.leading, 8)
    .padding(.trailing, 10)
    .padding(.vertical, 8)
    .headerGlass(in: .rect(cornerRadius: 16))
  }
}

extension EnvironmentValues {
  /// Where the account screens manage accounts.
  @Entry var accountManager: (any AccountManaging)? = nil
  /// Whether sheets' header buttons, as Accounts and Banned have them, and Accounts' guests, are on
  /// Liquid Glass, as they are everywhere but in pictures of them taken offscreen, which can't draw
  /// glass, and so turn it off.
  @Entry var headerDrawsGlass = true
}
