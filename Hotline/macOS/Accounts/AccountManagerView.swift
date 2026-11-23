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
  
  /// How many there are, once they've come.
  private var summary: Text {
    guard !self.loading else {
      return Text("Loading accounts…")
    }
    return Text("^[\(self.accounts.count) account](inflect: true)")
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
      GlassEffectContainer(spacing: AccountHeaderButtonStyle.spacing) {
        HStack(spacing: AccountHeaderButtonStyle.spacing) {
          HStack(spacing: 0) {
            Button {
              if let account = self.selection {
                self.editAccount(account)
              }
            } label: {
              Image(systemName: "pencil")
            }
            .buttonStyle(AccountHeaderButtonStyle(joined: true))
            .help("Edit Account")
            
            Button {
              if let account = self.selection {
                self.deleteAccount(account)
              }
            } label: {
              Image(systemName: "trash")
            }
            .buttonStyle(AccountHeaderButtonStyle(joined: true))
            .help("Delete Account")
          }
          .disabled(self.selection == nil)
          .accountHeaderJoined()
          
          Button {
            self.newAccount()
          } label: {
            Image(systemName: "plus")
          }
          .buttonStyle(AccountHeaderButtonStyle(prominent: true))
          .help("New Account")
        }
      }
    }
  }
  
  private var accountList: some View {
    List(self.accounts, id: \.self, selection: self.$selection) { account in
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

/// A symbol's button in the accounts' header, as a toolbar's are from macOS 26: round Liquid Glass
/// that gives as it's clicked, in the text's color, and faint when it can't be clicked. Prominent,
/// it's glass in the accent, or a server's theme's, with a white symbol, as a default button is.
/// Joined with the buttons beside it, it's the symbol alone, on the one piece of glass that
/// `accountHeaderJoined()` puts behind them all.
///
/// Joined buttons don't each have glass of their own, joined with `glassEffectUnion`, as each one's
/// glass that gives as it's clicked then takes clicks across the whole piece, and the last one's
/// gets them all.
private struct AccountHeaderButtonStyle: ButtonStyle {
  /// How big each button is, across and down.
  static let size: CGFloat = 32
  /// The room between a button on its own and the buttons joined beside it.
  static let spacing: CGFloat = 8

  var prominent = false
  var joined = false

  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.serverTheme) private var theme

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
      .font(.system(size: 14, weight: tinted ? .semibold : .medium))
      .foregroundStyle(tinted ? AnyShapeStyle(.white) : self.isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
      .frame(width: Self.size, height: Self.size)
      .contentShape(.capsule)
    if self.joined {
      // On its group's glass, so it shows it's clicked itself.
      label
        .opacity(configuration.isPressed ? 0.5 : 1)
    }
    else {
      // Giving as it's clicked only when it can be.
      label.glassEffect(tinted ? .regular.tint(self.accent).interactive() : self.isEnabled ? .regular.interactive() : .regular, in: .capsule)
    }
  }
}

private extension View {
  /// Buttons joined into one piece: one capsule of glass behind them all.
  func accountHeaderJoined() -> some View {
    self.glassEffect(.regular, in: .capsule)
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

extension HotlineState: AccountManaging {}

extension EnvironmentValues {
  /// Where the account screens manage accounts.
  @Entry var accountManager: (any AccountManaging)? = nil
}
