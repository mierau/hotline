import Foundation
import Network
import NetSocket

// MARK: - Events

/// Events that can be received from a Hotline server
///
/// These are unsolicited messages sent by the server (not replies to requests).
/// Subscribe to the `events` stream to receive them.
/// What a private message is, as the server says with it: one someone wrote, or one the server
/// sent for them, as a reply to one of yours.
public enum HotlinePrivateMessageKind: Sendable, Equatable {
  /// Written by them.
  case message
  /// Their automatic response, sent back for a message of yours.
  case automaticResponse
  /// That they don't take private messages, sent back for a message of yours.
  case refusedMessage
  /// That they don't take private chat.
  case refusedChat

  /// From the options sent with it, which are one of Send Instant Message's: 1 for a message,
  /// 2 and 3 for refusing messages and chat, and 4 for an automatic response. Mobius sends its
  /// automatic responses as 1, as messages, so they can't be told apart there.
  public init(options: Int?) {
    switch options {
    case 2:
      self = .refusedMessage
    case 3:
      self = .refusedChat
    case 4:
      self = .automaticResponse
    default:
      self = .message
    }
  }
}

public enum HotlineEvent: Sendable {
  /// Server sent a chat message
  case chatMessage(String)
  /// A user's information changed (name, icon, status)
  case userChanged(HotlineUser)
  /// A user disconnected from the server
  case userDisconnected(UInt16)
  /// Server sent a broadcast message
  case serverMessage(String)
  /// Chat of yours a server turned away, and why, when it answers to say so, as Mobius and this
  /// app's own server do, though classic servers never answer chat. `chatID` is the private chat it
  /// was for, or nil for the public one.
  case chatNotSent(text: String, chatID: UInt32?, reason: String?)
  /// Received a private message from a user, by their ID and the name the server sends with it,
  /// with the message of yours it's a reply to, when they quoted one, and whether they wrote it or
  /// the server sent it for them
  case privateMessage(userID: UInt16, name: String?, message: String, quoting: String?, kind: HotlinePrivateMessageKind)
  /// Server sent a news post notification
  case newsPost(String)
  /// Server sent agreement (nil text means no agreement required)
  case showAgreement(String?)
  /// Server sent user access permissions
  case userAccess(HotlineUserAccessOptions)
  /// Server sent a disconnect message (client should disconnect after receiving)
  case disconnectMessage(String)
  /// Someone invited you to a private chat, with its subject if the server says
  case chatInvitation(chatID: UInt32, userID: UInt16, name: String, subject: String)
  /// A message in a private chat you're in
  case privateChatMessage(chatID: UInt32, text: String)
  /// Someone joined a private chat you're in, or their info there changed
  case privateChatUserChanged(chatID: UInt32, user: HotlineUser)
  /// Someone left a private chat you're in
  case privateChatUserLeft(chatID: UInt32, userID: UInt16)
  /// A private chat you're in has a new subject
  case privateChatSubject(chatID: UInt32, subject: String)
  /// A download's moved up in the server's line, which it's in while all the server's download
  /// slots are full: its reference number, and its place, 1 for next
  case downloadQueued(reference: UInt32, position: Int)
  /// The server has a new banner to show, or, with its agreement, says where its banner is
  case serverBanner(HotlineServerBanner)
}

/// Where a server's banner is, as the server says, in a Server Banner message (122), or with its
/// agreement (109): at a web address, in the message itself, or to ask it for with Download Banner
/// (212), as the client does at login.
public enum HotlineServerBanner: Sendable, Equatable {
  case url(URL)
  case data(Data)
  case download

  /// The type that says it's at a web address: 1, or as a Server Banner message has it, 'URL '.
  private static let urlTypes: Set<Int> = [1, Int("URL ".fourCharCode())]

  /// What a message says about the banner, or nil if it says nothing, or gives a web address that
  /// isn't one.
  init?(from transaction: HotlineTransaction) {
    if let field = transaction.getField(type: .serverBanner), !field.data.isEmpty {
      self = .data(Data(field.data))
      return
    }
    guard let type = transaction.getField(type: .serverBannerType)?.getInteger() else {
      return nil
    }
    guard Self.urlTypes.contains(type) else {
      self = .download
      return
    }
    guard let address = transaction.getField(type: .serverBannerURL)?.getString()?.trimmingCharacters(in: .whitespacesAndNewlines),
          let url = URL(string: address), url.scheme != nil, url.host() != nil else {
      return nil
    }
    self = .url(url)
  }
}

// MARK: - Errors

/// Errors that can occur during Hotline operations
public enum HotlineClientError: Error {
  /// Connection failed
  case connectionFailed(Error)
  /// Server responded with an error code
  case serverError(code: UInt32, message: String?)
  /// Transaction timed out waiting for reply
  case timeout
  /// Client is not connected
  case notConnected
  /// Invalid response from server
  case invalidResponse
  /// Login failed
  case loginFailed(String?)
  /// More than a transaction's field can hold
  case tooLong
  /// A port no server can be on, from a link, a bookmark, or a typed address
  case invalidPort(Int)

  var userMessage: String {
    switch self {
    case .invalidPort(let port):
      "Port \(port) isn't one a server can be on"
    case .connectionFailed:
      "Failed to connect to server"
    case .serverError(let code, let message):
      message ?? "Server error: \(code)"
    case .timeout:
      "Request could not be completed"
    case .notConnected:
      "Not connected"
    case .invalidResponse:
      "Server returned an invalid response"
    case .loginFailed(let message):
      message ?? "Login failed"
    case .tooLong:
      "Too long to send"
    }
  }
}

// MARK: - Login Info

/// Information needed to log in to a Hotline server
public struct HotlineLogin: Sendable {
  let login: String
  let password: String
  let username: String
  let iconID: UInt16

  public init(login: String, password: String, username: String, iconID: UInt16) {
    self.login = login
    self.password = password
    self.username = username
    self.iconID = iconID
  }
}

// MARK: - Server Info

/// Information about the connected server
public struct HotlineServerInfo: Sendable {
  let name: String?
  let version: UInt16
  /// What it says it does beyond classic servers, or nothing, as classic servers don't say.
  let features: HotlineServerFeatures
  let supportsFileSearch: Bool

  public init(name: String?, version: UInt16, features: HotlineServerFeatures = [], supportsFileSearch: Bool = false) {
    self.name = name
    self.version = version
    self.features = features
    self.supportsFileSearch = supportsFileSearch
  }
}

// MARK: - Hotline Client

/// A client for connecting to and interacting with Hotline servers.
///
/// Example usage:
/// ```swift
/// let client = try await HotlineClient.connect(
///   host: "server.example.com",
///   port: 5500,
///   login: HotlineLogin(login: "unnamed", password: "", username: "John", iconID: 414)
/// )
///
/// // Listen for events
/// Task {
///   for await event in client.events {
///     switch event {
///     case .chatMessage(let text):
///       print("Chat: \(text)")
///     case .userChanged(let user):
///       print("User changed: \(user.name)")
///     default:
///       break
///     }
///   }
/// }
///
/// // Send chat message
/// try await client.sendChat("Hello world!")
///
/// // Get user list
/// let users = try await client.getUserList()
/// ```
public actor HotlineClient {
  // MARK: - Properties

  private let socket: NetSocket
  private var serverInfo: HotlineServerInfo?
  private var pendingFileSearchIDs: Set<UInt32> = []
  private var listingEncoding: String.Encoding?
  private var fileEncoding: String.Encoding? {
    self.serverInfo?.supportsFileSearch == true ? (self.listingEncoding ?? .macOSRoman) : nil
  }
  private var loginInfo: HotlineLogin?
  private var isConnected: Bool = true

  /// Information about the connected server (name and version)
  public var server: HotlineServerInfo? {
    return serverInfo
  }

  // Event streaming
  private let eventContinuation: AsyncStream<HotlineEvent>.Continuation
  public let events: AsyncStream<HotlineEvent>

  // Transaction tracking for request/reply pattern
  private var pendingTransactions: [UInt32: CheckedContinuation<HotlineTransaction, Error>] = [:]
  /// Chat sent lately, by transaction, to tell which it was when a server answers that it wasn't
  /// let through. Kept for a minute, as servers that never answer chat would otherwise fill it.
  private var chatSent: [UInt32: (text: String, chatID: UInt32?, at: ContinuousClock.Instant)] = [:]

  // Server version from login
  public private(set) var serverVersion: UInt16 = 0

  // Receive loop task
  private var receiveTask: Task<Void, Never>?

  // Keep-alive timer
  private var keepAliveTask: Task<Void, Never>?

  /// When it last sent or heard anything at all, for keeping a quiet connection alive.
  private var lastTraffic: ContinuousClock.Instant = .now

  /// When it last sent the server anything but a keep-alive. Servers go by that to say you're idle,
  /// and Mobius doesn't count keep-alives.
  private var lastActivity: ContinuousClock.Instant = .now

  /// How long since the server last heard anything from you that it counts as doing something there,
  /// which is how long you've seemed idle to it.
  public var timeSinceActivity: Duration {
    ContinuousClock.now - self.lastActivity
  }

  // Transaction IDs
  private var nextTransactionID: UInt32 = 1
  private func generateTransactionID() -> UInt32 {
    defer { self.nextTransactionID += 1 }
    return self.nextTransactionID
  }

  // MARK: - Connection

  /// The handshake a connection to a Hotline server starts with, before logging in.
  ///
  /// - Throws: `HotlineClientError.connectionFailed` if what answers isn't a Hotline server, or
  ///   turns the connection down
  private static func handshake(on socket: NetSocket) async throws {
    print("HotlineClient: Sending handshake...")
    try await socket.write(Data(endian: .big, {
      "TRTP".fourCharCode() // 'TRTP' protocol ID
      "HOTL".fourCharCode() // 'HOTL' sub-protocol ID
      UInt16(0x0001) // Version
      UInt16(0x0002) // Sub-version
    }))
    let handshakeResponse = try await socket.read(8)
    print("HotlineClient: Handshake response received")

    // Verify handshake
    guard handshakeResponse.prefix(4) == Data([0x54, 0x52, 0x54, 0x50]) else {
      print("HotlineClient: Invalid handshake response")
      throw HotlineClientError.connectionFailed(
        NSError(domain: "HotlineClient", code: -1, userInfo: [
          NSLocalizedDescriptionKey: "Invalid handshake response"
        ])
      )
    }

    let errorCode = handshakeResponse.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
    guard errorCode.bigEndian == 0 else {
      print("HotlineClient: Handshake failed with error code \(errorCode)")
      throw HotlineClientError.connectionFailed(
        NSError(domain: "HotlineClient", code: Int(errorCode), userInfo: [
          NSLocalizedDescriptionKey: "Handshake failed with error code \(errorCode)"
        ])
      )
    }
  }

  /// Checks for a Hotline server on a port, over TLS or not: connects, makes the handshake every
  /// connection starts with, and closes, without logging in, so it doesn't show up on the server.
  ///
  /// - Parameter timeout: How long to wait for the connection, and then for the handshake.
  /// - Throws: `HotlineClientError.connectionFailed` if there's nothing there, or it isn't a Hotline
  ///   server, as it is over TLS, if `tls` is on, or it didn't answer in time
  public static func check(host: String, port: UInt16, tls: TLSPolicy = .disabled, timeout: TimeInterval) async throws {
    let socket: NetSocket
    do {
      socket = try await Task.withTimeout(seconds: timeout) {
        try await NetSocket.connect(host: host, port: port, tls: tls)
      }
    }
    catch let socketError as NetSocketError {
      throw HotlineClientError.connectionFailed(socketError)
    }
    catch let timeoutError as TaskTimeoutError {
      throw HotlineClientError.connectionFailed(timeoutError)
    }

    do {
      try await Task.withTimeout(seconds: timeout) {
        try await Self.handshake(on: socket)
      }
      await socket.close()
    }
    catch {
      await socket.close()
      if error is HotlineClientError {
        throw error
      }
      throw HotlineClientError.connectionFailed(error)
    }
  }

  /// Connect to a Hotline server and log in
  ///
  /// This method:
  /// 1. Establishes TCP connection
  /// 2. Performs handshake
  /// 3. Logs in with provided credentials
  /// 4. Starts event streaming and keep-alive
  ///
  /// - Parameters:
  ///   - host: Server hostname or IP address
  ///   - port: Server port (default: 5500), or its TLS port, for TLS
  ///   - tls: TLS policy (default: disabled for Hotline)
  ///   - connectTimeout: How long to wait for the connection, and its TLS handshake, and then for
  ///     the server to answer the Hotline handshake, before giving up, or nil to wait as long as the
  ///     network does
  ///   - reachTimeout: How many seconds to wait to reach the port at all, before any TLS handshake,
  ///     or nil to wait as long as the network does. A port that isn't reached in that time had
  ///     nothing on the other end to see the connection.
  ///   - login: Login credentials and user info
  ///   - willLogIn: Called once the server's answered the Hotline handshake, as it sends the login
  /// - Returns: Connected and logged-in client
  /// - Throws: `HotlineClientError` if connection or login fails
  public static func connect(
    host: String,
    port: UInt16 = 5500,
    tls: TLSPolicy = .disabled,
    connectTimeout: TimeInterval? = nil,
    reachTimeout: Int? = nil,
    login: HotlineLogin,
    willLogIn: (@Sendable () async -> Void)? = nil
  ) async throws -> HotlineClient {
    print("HotlineClient.connect(): Starting connection to \(host):\(port)\(tls.enabled ? " over TLS" : "") as '\(login.username)'")

    // Connect socket
    print("HotlineClient.connect(): Connecting socket...")
    let socket: NetSocket
    do {
      var config = NetSocket.Config()
      config.enableKeepAlive = true
      config.keepAliveIdleTime = 60
      let socketConfig = config
      let connectSocket: @Sendable () async throws -> NetSocket = {
        if let reachTimeout, let nwPort = NWEndpoint.Port(rawValue: port) {
          return try await NetSocket.connect(host: NWEndpoint.Host(host), port: nwPort, config: socketConfig, parameters: Self.parameters(tls: tls, reachTimeout: reachTimeout))
        }
        return try await NetSocket.connect(host: host, port: port, tls: tls, config: socketConfig)
      }
      if let connectTimeout {
        socket = try await Task.withTimeout(seconds: connectTimeout) {
          try await connectSocket()
        }
      }
      else {
        socket = try await connectSocket()
      }
    }
    catch let socketError as NetSocketError {
      if case .failed(_) = socketError {
        throw HotlineClientError.connectionFailed(socketError)
      }
      throw socketError
    }
    catch let timeout as TaskTimeoutError {
      throw HotlineClientError.connectionFailed(timeout)
    }
    print("HotlineClient.connect(): Socket connected")

    // Perform handshake, in time, if there's a time to wait, as something that isn't a Hotline
    // server might never answer it.
    do {
      if let connectTimeout {
        try await Task.withTimeout(seconds: connectTimeout) {
          try await Self.handshake(on: socket)
        }
      }
      else {
        try await Self.handshake(on: socket)
      }
    } catch let timeout as TaskTimeoutError {
      await socket.close()
      throw HotlineClientError.connectionFailed(timeout)
    } catch {
      await socket.close()
      throw error
    }

    // Create client
    print("HotlineClient.connect(): Creating client instance")
    let client = HotlineClient(socket: socket)

    // Start receive loop
    print("HotlineClient.connect(): Starting receive loop")
    await client.startReceiveLoop()

    // Perform login
    print("HotlineClient.connect(): Performing login")
    await willLogIn?()
    let serverInfo: HotlineServerInfo
    do {
      serverInfo = try await client.performLogin(login)
    } catch {
      // Stops the receive loop and closes the socket.
      await client.disconnect()
      throw error
    }
    await client.setServerInfo(serverInfo)
    await client.setLoginInfo(login)
    await client.setServerVersion(serverInfo.version)
    print("HotlineClient.connect(): Login successful, server v\(serverInfo.version)")

    return client
  }

  /// TCP that gives up reaching the port after `reachTimeout` seconds, with TLS on it, if `tls` has
  /// it on, set up as `tls` has it.
  private static func parameters(tls: TLSPolicy, reachTimeout: Int) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.connectionTimeout = reachTimeout
    guard tls.enabled else {
      return NWParameters(tls: nil, tcp: tcp)
    }
    let options = NWProtocolTLS.Options()
    tls.configure?(options)
    return NWParameters(tls: options, tcp: tcp)
  }

  private init(socket: NetSocket) {
    self.socket = socket

    // Set up event stream
    var continuation: AsyncStream<HotlineEvent>.Continuation!
    self.events = AsyncStream { cont in
      continuation = cont
    }
    self.eventContinuation = continuation
  }

  private func setServerInfo(_ info: HotlineServerInfo) {
    self.serverInfo = info
  }

  private func setLoginInfo(_ login: HotlineLogin) {
    self.loginInfo = login
  }

  private func setServerVersion(_ version: UInt16) {
    self.serverVersion = version
  }

  // MARK: - Login

  private func performLogin(_ login: HotlineLogin) async throws -> HotlineServerInfo {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .login)
    transaction.setFieldEncodedString(type: .userLogin, val: login.login)
    transaction.setFieldEncodedString(type: .userPassword, val: login.password)
    transaction.setFieldUInt16(type: .userIconID, val: login.iconID)
    transaction.setFieldString(type: .userName, val: login.username)
    transaction.setFieldUInt32(type: .versionNumber, val: 123)
    transaction.setFieldUInt32(type: .capabilities, val: HotlineFileSearch.capability)

    let reply = try await sendTransaction(transaction)
    
    guard reply.errorCode == 0 else {
      let errorText = reply.getField(type: .errorText)?.getString()
      throw HotlineClientError.loginFailed(errorText)
    }

    // All servers send a server version.
    let serverVersion = reply.getField(type: .versionNumber)?.getUInt16() ?? 123
    
    // Later clients send a name and banner ID.
    let serverName = reply.getField(type: .serverName)?.getString()
//    let serverBannerID = reply.getField(type: .communityBannerID)?.getInteger()
    // Servers that do more than classic ones say what.
    let features = HotlineServerFeatures(rawValue: reply.getField(type: .serverFeatures)?.getUInt32() ?? 0)

    return HotlineServerInfo(
      name: serverName,
      version: serverVersion,
      features: features,
      supportsFileSearch: HotlineFileSearch.negotiated(reply)
    )
  }

  // MARK: - Disconnect

  /// Disconnect from the server
  ///
  /// Closes the socket and stops all background tasks.
  public func disconnect() async {
    guard isConnected else {
      return
    }

    isConnected = false

    print("HotlineClient.disconnect(): Starting disconnect")
    self.receiveTask?.cancel()
    self.keepAliveTask?.cancel()
    await self.socket.close()
    self.failAllPendingTransactions(HotlineClientError.notConnected)
    self.eventContinuation.finish()
    print("HotlineClient.disconnect(): Disconnect complete")
  }

  // MARK: - Receive Loop

  private func startReceiveLoop() {
    print("HotlineClient.startReceiveLoop(): Creating receive task")
    self.receiveTask = Task { [weak self] in
      guard let self else {
        return
      }

      do {
        while !Task.isCancelled {
          // Read transaction from socket
          let transaction = try await self.socket.receive(HotlineTransaction.self, endian: .big)
          await self.handleTransaction(transaction)
        }
        print("HotlineClient.startReceiveLoop(): Task cancelled, exiting loop")
      } catch {
        if Task.isCancelled || error is CancellationError {
          print("HotlineClient.startReceiveLoop(): Receive loop cancelled")
        } else {
          print("HotlineClient.startReceiveLoop(): Receive loop error: \(error)")
          await self.disconnect()
        }
      }
      print("HotlineClient.startReceiveLoop(): Receive loop ended")
    }
  }

  private func handleTransaction(_ transaction: HotlineTransaction) {
    print("HotlineClient: <= \(transaction.type) [\(transaction.id)]")
    self.lastTraffic = .now

    // Check if this is a reply to a pending transaction
    if transaction.isReply == 1 || transaction.type == .reply {
      handleReply(transaction)
      return
    }

    // Handle unsolicited server messages (events)
    handleEvent(transaction)
  }

  private func handleReply(_ transaction: HotlineTransaction) {
    guard let continuation = pendingTransactions.removeValue(forKey: transaction.id) else {
      // Chat isn't waited on, but a server may answer it to say it wasn't sent.
      if let sent = self.chatSent.removeValue(forKey: transaction.id) {
        if transaction.errorCode != 0 {
          let reason = transaction.getField(type: .errorText)?.getString()
          self.eventContinuation.yield(.chatNotSent(text: sent.text, chatID: sent.chatID, reason: reason))
        }
        return
      }
      print("HotlineClient: Received reply for unknown transaction \(transaction.id)")
      return
    }

    if transaction.errorCode != 0 && !self.pendingFileSearchIDs.contains(transaction.id) {
      let errorText = transaction.getField(type: .errorText)?.getString()
      continuation.resume(throwing: HotlineClientError.serverError(
        code: transaction.errorCode,
        message: errorText
      ))
    } else {
      continuation.resume(returning: transaction)
    }
  }

  private func handleEvent(_ transaction: HotlineTransaction) {
    switch transaction.type {
    case .chatMessage:
      if let text = transaction.getField(type: .data)?.getString() {
        // A private chat's messages have its ID. Some servers give the public chat's as 0.
        if let chatID = transaction.getField(type: .chatID)?.getInteger(), chatID != 0 {
          eventContinuation.yield(.privateChatMessage(chatID: UInt32(truncatingIfNeeded: chatID), text: text))
        } else {
          eventContinuation.yield(.chatMessage(text))
        }
      }

    case .notifyOfUserChange:
      if let usernameField = transaction.getField(type: .userName),
         let username = usernameField.getString(),
         let userID = transaction.getField(type: .userID)?.getUInt16(),
         let iconID = transaction.getField(type: .userIconID)?.getUInt16(),
         let flags = transaction.getField(type: .userFlags)?.getUInt16() {
        let user = HotlineUser(id: userID, iconID: iconID, status: flags, name: username)
        eventContinuation.yield(.userChanged(user))
      }

    case .notifyOfUserDelete:
      if let userID = transaction.getField(type: .userID)?.getUInt16() {
        eventContinuation.yield(.userDisconnected(userID))
      }

    case .serverMessage:
      if let message = transaction.getField(type: .data)?.getString() {
        if let userID = transaction.getField(type: .userID)?.getUInt16() {
          // The message of yours it's a reply to, when they quoted it, as clients from 1.5 on do.
          let quoting = transaction.getField(type: .quotingMessage)?.getString().flatMap { $0.isEmpty ? nil : $0 }
          let kind = HotlinePrivateMessageKind(options: transaction.getField(type: .options)?.getInteger())
          // Who it's from by name too, as servers send it, for someone the user list doesn't have.
          let name = transaction.getField(type: .userName)?.getString()
          eventContinuation.yield(.privateMessage(userID: userID, name: name, message: message, quoting: quoting, kind: kind))
        } else {
          eventContinuation.yield(.serverMessage(message))
        }
      }

    case .showAgreement:
      let text: String?
      if transaction.getField(type: .noServerAgreement) == nil,
         let agreementText = transaction.getField(type: .data)?.getString() {
        text = agreementText
      } else {
        text = nil
      }
      eventContinuation.yield(.showAgreement(text))
      // Where the banner is, if the agreement says.
      if let banner = HotlineServerBanner(from: transaction) {
        eventContinuation.yield(.serverBanner(banner))
      }

    case .userAccess:
      if let accessValue = transaction.getField(type: .userAccess)?.getUInt64() {
        eventContinuation.yield(.userAccess(HotlineUserAccessOptions(rawValue: accessValue)))
      }

    case .newMessage:
      if let message = transaction.getField(type: .data)?.getString() {
        eventContinuation.yield(.newsPost(message))
      }

    case .inviteToChat:
      if let chatID = transaction.getField(type: .chatID)?.getInteger(),
         let userID = transaction.getField(type: .userID)?.getUInt16() {
        let name = transaction.getField(type: .userName)?.getString() ?? ""
        // Not in the protocol, but some servers might send it.
        let subject = transaction.getField(type: .chatSubject)?.getString() ?? ""
        eventContinuation.yield(.chatInvitation(chatID: UInt32(truncatingIfNeeded: chatID), userID: userID, name: name, subject: subject))
      }

    case .notifyChatOfUserChange:
      if let chatID = transaction.getField(type: .chatID)?.getInteger(),
         let userID = transaction.getField(type: .userID)?.getUInt16(),
         let name = transaction.getField(type: .userName)?.getString() {
        let iconID = transaction.getField(type: .userIconID)?.getUInt16() ?? 0
        let flags = transaction.getField(type: .userFlags)?.getUInt16() ?? 0
        let user = HotlineUser(id: userID, iconID: iconID, status: flags, name: name)
        eventContinuation.yield(.privateChatUserChanged(chatID: UInt32(truncatingIfNeeded: chatID), user: user))
      }

    case .notifyChatOfUserDelete:
      if let chatID = transaction.getField(type: .chatID)?.getInteger(),
         let userID = transaction.getField(type: .userID)?.getUInt16() {
        eventContinuation.yield(.privateChatUserLeft(chatID: UInt32(truncatingIfNeeded: chatID), userID: userID))
      }

    case .notifyChatSubject:
      if let chatID = transaction.getField(type: .chatID)?.getInteger() {
        let subject = transaction.getField(type: .chatSubject)?.getString() ?? ""
        eventContinuation.yield(.privateChatSubject(chatID: UInt32(truncatingIfNeeded: chatID), subject: subject))
      }

    case .serverBanner:
      if let banner = HotlineServerBanner(from: transaction) {
        eventContinuation.yield(.serverBanner(banner))
      }

    case .downloadInfo:
      if let reference = transaction.getField(type: .referenceNumber)?.getUInt32(),
         let position = transaction.getField(type: .waitingCount)?.getInteger() {
        eventContinuation.yield(.downloadQueued(reference: reference, position: position))
      }

    case .disconnectMessage:
      let message = transaction.getField(type: .data)?.getString() ?? "You have been disconnected."
      eventContinuation.yield(.disconnectMessage(message))
      Task {
        await self.disconnect()
      }

    default:
      print("HotlineClient: Unhandled event type \(transaction.type)")
    }
  }

  // MARK: - Transaction Sending

  /// Sends a message to the server. Anything but a keep-alive is you doing something there, as
  /// servers count it.
  private func send(_ transaction: HotlineTransaction) async throws {
    try await self.socket.send(transaction, endian: .big)
    self.lastTraffic = .now
    if transaction.type != .connectionKeepAlive {
      self.lastActivity = .now
    }
  }

  @discardableResult
  private func sendTransaction(_ transaction: HotlineTransaction, timeout: TimeInterval = 30.0) async throws -> HotlineTransaction {
    print("HotlineClient: => \(transaction.type) [\(transaction.id)]")

    do {
      return try await Task.withTimeout(seconds: timeout) {
        try await self.sendAndAwaitReply(transaction)
      }
    } catch is TaskTimeoutError {
      throw HotlineClientError.timeout
    } catch let error as HotlineClientError {
      print("Hotline Client Error: \(error)")
      throw error
    } catch {
      throw error
    }
  }

  private func storePendingTransaction(id: UInt32, continuation: CheckedContinuation<HotlineTransaction, Error>) {
    self.pendingTransactions[id] = continuation
  }

  /// Sends a transaction and waits for its reply, which is expected before the transaction goes
  /// out. A reply that comes straight back, as from a server on this Mac, could otherwise arrive
  /// while the send is finishing and be dropped as a reply to nothing, leaving the wait to time out.
  private func sendAndAwaitReply(_ transaction: HotlineTransaction) async throws -> HotlineTransaction {
    let transactionID = transaction.id
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        self.storePendingTransaction(id: transactionID, continuation: continuation)
        Task {
          await self.sendExpectingReply(transaction)
        }
      }
    } onCancel: { [weak self] in
      Task { await self?.failPendingTransaction(id: transactionID, error: HotlineClientError.timeout) }
    }
  }

  /// Sends a transaction whose reply is already expected, and stops expecting it if the send fails.
  private func sendExpectingReply(_ transaction: HotlineTransaction) async {
    do {
      try await self.send(transaction)
    } catch {
      self.failPendingTransaction(id: transaction.id, error: error)
    }
  }

  private func failPendingTransaction(id: UInt32, error: Error) {
    guard let continuation = self.pendingTransactions.removeValue(forKey: id) else { return }
    continuation.resume(throwing: error)
  }

  private func failAllPendingTransactions(_ error: Error) {
    guard !self.pendingTransactions.isEmpty else { return }
    let continuations = self.pendingTransactions
    self.pendingTransactions.removeAll()
    for (_, continuation) in continuations {
      continuation.resume(throwing: error)
    }
  }

  // MARK: - Keep-Alive

  /// How long a connection can go without anything either way before it's kept alive, as the
  /// original client did. Whatever comes from the server keeps it alive as well as a keep-alive.
  private static let keepAliveAfter: Duration = .seconds(180)

  public func startKeepAlive() {
    self.keepAliveTask?.cancel()
    self.keepAliveTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(15))
        await self?.keepAliveIfQuiet()
      }
    }
  }

  private func keepAliveIfQuiet() async {
    guard ContinuousClock.now - self.lastTraffic >= Self.keepAliveAfter else {
      return
    }
    await self.sendKeepAlive()
  }

  private func sendKeepAlive() async {
    do {
      if let version = self.serverInfo?.version, version >= 185 {
        let transaction = HotlineTransaction(id: self.generateTransactionID(), type: .connectionKeepAlive)
        try await self.send(transaction)
      } else {
        // Older servers: send getUserNameList as keep-alive
        let _ = try? await self.getUserList()
      }
    } catch {
      print("HotlineClient: Keep-alive failed: \(error)")
    }
  }

  // MARK: - Chat
  
  /// Broadcast a message to the server
  ///
  /// - Parameters:
  ///   - message: Text to send
  ///   - encoding: Text encoding (default: UTF-8)
  public func sendBroadcast(_ message: String, encoding: String.Encoding = .utf8, announce: Bool = false) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .userBroadcast)
    transaction.setFieldString(type: .data, val: message, encoding: encoding)
    try await self.send(transaction)
  }

  /// Send a chat message to the server
  ///
  /// - Parameters:
  ///   - message: Text to send
  ///   - encoding: Text encoding (default: UTF-8)
  ///   - announce: Whether this is an announcement (admin only, default: false)
  public func sendChat(_ message: String, encoding: String.Encoding = .utf8, announce: Bool = false, chatID: UInt32? = nil) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .sendChat)
    transaction.setFieldString(type: .data, val: message, encoding: encoding)
    transaction.setFieldUInt16(type: .chatOptions, val: announce ? 1 : 0)
    if let chatID {
      transaction.setFieldUInt32(type: .chatID, val: chatID)
    }

    let now = ContinuousClock.now
    self.chatSent = self.chatSent.filter { now - $0.value.at < .seconds(60) }
    self.chatSent[transaction.id] = (message, chatID, now)
    try await self.send(transaction)
  }

  // MARK: - Private Chat

  /// Start a private chat, inviting people to it
  ///
  /// - Parameter userIDs: Who to invite
  /// - Returns: The new chat's ID
  public func inviteToNewChat(userIDs: [UInt16]) async throws -> UInt32 {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .inviteToNewChat)
    for userID in userIDs {
      transaction.setFieldUInt16(type: .userID, val: userID)
    }

    let reply = try await self.sendTransaction(transaction)
    guard let chatID = reply.getField(type: .chatID)?.getInteger() else {
      throw HotlineClientError.invalidResponse
    }
    return UInt32(truncatingIfNeeded: chatID)
  }

  /// Invite someone to a private chat you're in
  ///
  /// - Parameters:
  ///   - userID: Who to invite
  ///   - chatID: The chat
  public func inviteToChat(userID: UInt16, chatID: UInt32) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .inviteToChat)
    transaction.setFieldUInt16(type: .userID, val: userID)
    transaction.setFieldUInt32(type: .chatID, val: chatID)

    try await self.send(transaction)
  }

  /// Join a private chat you were invited to
  ///
  /// - Parameter chatID: The chat
  /// - Returns: Its subject, and who's in it
  public func joinChat(_ chatID: UInt32) async throws -> (subject: String, users: [HotlineUser]) {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .joinChat)
    transaction.setFieldUInt32(type: .chatID, val: chatID)

    let reply = try await self.sendTransaction(transaction)
    let subject = reply.getField(type: .chatSubject)?.getString() ?? ""
    let users = reply.getFieldList(type: .userNameWithInfo).compactMap { $0.getUser() }
    return (subject, users)
  }

  /// Turn down an invitation to a private chat
  ///
  /// - Parameter chatID: The chat
  public func rejectChatInvite(_ chatID: UInt32) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .rejectChatInvite)
    transaction.setFieldUInt32(type: .chatID, val: chatID)

    try await self.send(transaction)
  }

  /// Leave a private chat
  ///
  /// - Parameter chatID: The chat
  public func leaveChat(_ chatID: UInt32) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .leaveChat)
    transaction.setFieldUInt32(type: .chatID, val: chatID)

    try await self.send(transaction)
  }

  /// Set a private chat's subject, for everyone in it
  ///
  /// - Parameters:
  ///   - subject: The subject
  ///   - chatID: The chat
  ///   - encoding: Text encoding (default: UTF-8)
  public func setChatSubject(_ subject: String, chatID: UInt32, encoding: String.Encoding = .utf8) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .setChatSubject)
    transaction.setFieldUInt32(type: .chatID, val: chatID)
    transaction.setFieldString(type: .chatSubject, val: subject, encoding: encoding)

    try await self.send(transaction)
  }

  // MARK: - Users

  /// Get the list of users currently connected to the server
  ///
  /// - Returns: Array of connected users
  public func getUserList() async throws -> [HotlineUser] {
    let transaction = HotlineTransaction(id: self.generateTransactionID(), type: .getUserNameList)
    let reply = try await sendTransaction(transaction)

    // Without any that are cut short.
    return reply.getFieldList(type: .userNameWithInfo).compactMap { $0.getUser() }
  }

  /// Send a private instant message to a user, and wait for the server to say it has it, as servers
  /// do, and the original client waited for
  ///
  /// - Parameters:
  ///   - message: Text to send
  ///   - userID: Target user ID
  ///   - quoting: The message of theirs it's a reply to, if it is one
  ///   - encoding: Text encoding (default: UTF-8)
  ///   - timeout: How long to wait for the server to say so, which servers do at once
  /// - Throws: The server's error, when it turns it away, as when they've gone, or
  ///   `HotlineClientError.timeout`, when it doesn't answer, as Mobius doesn't for a user ID that
  ///   nobody has
  public func sendInstantMessage(_ message: String, to userID: UInt16, quoting: String? = nil, encoding: String.Encoding = .utf8, timeout: TimeInterval = 5) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .sendInstantMessage)
    transaction.setFieldUInt16(type: .userID, val: userID)
    transaction.setFieldUInt32(type: .options, val: 1)
    transaction.setFieldString(type: .data, val: message.convertingLineEndings(to: .cr), encoding: encoding)
    // The message of theirs it's a reply to, which the server passes on with it.
    if let quoting, !quoting.isEmpty {
      transaction.setFieldString(type: .quotingMessage, val: quoting.convertingLineEndings(to: .cr), encoding: encoding)
    }

    try await self.sendTransaction(transaction, timeout: timeout)
  }
  
  /// Get information text about a user
  ///
  /// - Parameters:
  ///   - userID: Target user ID
  public func getClientInfoText(for userID: UInt16) async throws -> HotlineUserClientInfo? {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .getClientInfoText)
    transaction.setFieldUInt16(type: .userID, val: userID)

    let reply = try await self.sendTransaction(transaction)
    
    if let username = reply.getField(type: .userName)?.getString(),
       let info = reply.getField(type: .data)?.getString() {
      return HotlineUserClientInfo(username: username, details: info)
    }
    
    return nil
  }

  /// Update this client's user info (name, icon, options)
  ///
  /// - Parameters:
  ///   - username: Display name
  ///   - iconID: Icon ID
  ///   - options: User options flags
  ///   - autoresponse: Optional auto-response text
  public func setClientUserInfo(
    username: String,
    iconID: UInt16,
    options: HotlineUserOptions = [],
    autoresponse: String? = nil
  ) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .setClientUserInfo)
    transaction.setFieldString(type: .userName, val: username)
    transaction.setFieldUInt16(type: .userIconID, val: iconID)
    transaction.setFieldUInt16(type: .options, val: options.rawValue)

    if let autoresponse {
      transaction.setFieldString(type: .automaticResponse, val: autoresponse)
    }

    try await self.send(transaction)
  }
  
  /// Force a user to disconnect from the server
  ///
  /// - Parameters:
  ///   - userID: Target user ID
  ///   - options: If specified, temporarily or permanently ban the user
  ///   - name: Who they are, sent with a permanent ban without a reason, as the original client
  ///     did, for the original server to keep with it in its list of bans
  ///   - length: How long a temporary ban lasts, for a server that says it takes one, in
  ///     `HotlineServerFeatures.banLengths`. Others ban for their own while.
  ///   - reason: Why they're banned, which a server that takes ban lengths tells them, and keeps
  ///     with the ban, in place of their name
  public func disconnectUser(userID: UInt16, options: HotlineUserDisconnectOptions? = nil, name: String? = nil, length: Duration? = nil, reason: String? = nil) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .disconnectUser)

    transaction.setFieldUInt16(type: .userID, val: userID)
    if let options {
      transaction.setFieldUInt16(type: .options, val: options.rawValue)
      if let reason, !reason.isEmpty {
        transaction.setFieldString(type: .data, val: reason)
      } else if options == .permanentlyBan, let name, !name.isEmpty {
        transaction.setFieldString(type: .data, val: name)
      }
      if options == .temporarilyBan, let length {
        transaction.setFieldUInt32(type: .banLength, val: UInt32(clamping: length.components.seconds))
      }
    }

    try await self.sendTransaction(transaction)
  }

  // MARK: - Agreement

  /// Send agreement acceptance to the server
  ///
  /// The agreed transaction includes user info fields (username, icon, options)
  /// which the server uses to set up the client's identity.
  public func sendAgree(options: HotlineUserOptions = [], autoresponse: String? = nil) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .agreed)

    if let loginInfo {
      transaction.setFieldString(type: .userName, val: loginInfo.username)
      transaction.setFieldUInt16(type: .userIconID, val: loginInfo.iconID)
    }

    transaction.setFieldUInt16(type: .options, val: options.rawValue)

    if let autoresponse {
      transaction.setFieldString(type: .automaticResponse, val: autoresponse)
    }

    try await self.sendTransaction(transaction)
  }

  // MARK: - Files

  /// Search after completing the normal login and any required agreement.
  public func searchFiles(query: String, path: [String] = []) async throws -> (files: [HotlineFile], incomplete: Bool) {
    guard let encoding = self.fileEncoding else { throw HotlineFileSearch.Failure.declined }
    let request = try HotlineFileSearch.request(id: self.generateTransactionID(), query: query, path: path, encoding: encoding)
    // Keep the full reply so search can read its failure reason from field 1073.
    self.pendingFileSearchIDs.insert(request.id)
    defer { self.pendingFileSearchIDs.remove(request.id) }
    let reply = try await self.sendTransaction(request)
    return try HotlineFileSearch.results(reply, scope: path, encoding: encoding)
  }

  /// Get the file list for a directory
  ///
  /// - Parameter path: Directory path (empty for root)
  /// - Returns: Array of files and folders
  public func getFileList(path: [String] = []) async throws -> [HotlineFile] {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .getFileNameList)
    if !path.isEmpty {
      try transaction.setFieldPath(type: .filePath, val: path, fileEncoding: self.fileEncoding)
    }

    let reply = try await self.sendTransaction(transaction)

    let entries = reply.getFieldList(type: .fileNameWithInfo)
    if self.serverInfo?.supportsFileSearch == true, self.listingEncoding == nil {
      self.listingEncoding = HotlineFileSearch.listingEncoding(entries)
    }
    // Without any that are cut short.
    let files = entries.compactMap { $0.getFile(encoding: self.fileEncoding) }
    for file in files {
      file.path = path + [file.name]
    }
    return files
  }
  
  /// Address an existing item with the same bytes used to list it, including search hits.
  private func fileRequest(_ type: HotlineTransactionType, name: String, path: [String]) throws -> HotlineTransaction {
    var request = HotlineTransaction(id: self.generateTransactionID(), type: type)
    try request.setFileName(name, encoding: self.fileEncoding)
    try request.setFieldPath(type: .filePath, val: path, fileEncoding: self.fileEncoding)
    return request
  }

  /// Get detailed information about a file
  ///
  /// - Parameters:
  ///   - name: File name
  ///   - path: Directory path containing the file
  /// - Returns: File details or nil if not found
  public func getFileInfo(name: String, path: [String]) async throws -> FileDetails? {
    let transaction = try self.fileRequest(.getFileInfo, name: name, path: path)

    let reply = try await sendTransaction(transaction)

    guard
      let fileName = reply.getField(type: .fileName)?.getString(),
      let fileCreator = reply.getField(type: .fileCreatorString)?.getString(),
      let fileType = reply.getField(type: .fileTypeString)?.getString(),
      let fileCreateDate = reply.getField(type: .fileCreateDate)?.data.readDate(at: 0),
      let fileModifyDate = reply.getField(type: .fileModifyDate)?.data.readDate(at: 0)
    else {
      return nil
    }

    // Size field is not included in server reply for folders
    let fileSize = reply.getField(type: .fileSize)?.getInteger() ?? 0
    let fileComment = reply.getField(type: .fileComment)?.getString() ?? ""

    return FileDetails(
      // Get Info edits must address the selected hit, even if the server
      // spells it differently in its response.
      name: self.fileEncoding == nil ? fileName : name,
      path: path,
      size: fileSize,
      comment: fileComment,
      type: fileType,
      creator: fileCreator,
      created: fileCreateDate,
      modified: fileModifyDate
    )
  }
  
  /// Set a file's information (name/comment)
  ///
  /// - Parameters:
  ///   - name: File name
  ///   - path: Directory path containing the file
  ///   - newName: Name to set the file to
  ///   - comment: Comment to set on the file
  public func setFileInfo(name: String, path: [String], newName: String? = nil, comment: String? = nil, encoding: String.Encoding = .utf8) async throws {
    var transaction = try self.fileRequest(.setFileInfo, name: name, path: path)
    
    if let newName {
      try transaction.setFileName(newName, type: .fileNewName, encoding: self.fileEncoding)
    }
    
    if let comment {
      transaction.setFieldString(type: .fileComment, val: comment)
    }

    try await sendTransaction(transaction)
  }

  /// Delete a file or folder
  ///
  /// - Parameters:
  ///   - name: File or folder name
  ///   - path: Directory path containing the item
  /// - Returns: True if deletion succeeded
  public func deleteFile(name: String, path: [String]) async throws {
    let transaction = try self.fileRequest(.deleteFile, name: name, path: path)

    try await self.sendTransaction(transaction)
  }
  
  /// Create a folder
  ///
  /// - Parameters:
  ///   - name: New folder name
  ///   - path: Directory path for the new folder
  /// - Returns: True if creation succeeded
  public func newFolder(name: String, path: [String]) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .newFolder)
    transaction.setFieldString(type: .fileName, val: name)
    try transaction.setFieldPath(type: .filePath, val: path)
    try await self.sendTransaction(transaction)
  }

  /// Move a file or folder into another folder
  ///
  /// - Parameters:
  ///   - name: Name of the file or folder
  ///   - path: Directory path it's in
  ///   - newPath: Directory path to move it into (empty for root)
  public func moveFile(name: String, path: [String], to newPath: [String]) async throws {
    var transaction = try self.fileRequest(.moveFile, name: name, path: path)
    try transaction.setFieldPath(type: .fileNewPath, val: newPath, fileEncoding: self.fileEncoding)
    try await self.sendTransaction(transaction)
  }

  // MARK: - News

  /// Get news categories at a path
  ///
  /// - Parameter path: Category path (empty for root)
  /// - Returns: Array of news categories
  public func getNewsCategories(path: [String] = []) async throws -> [HotlineNewsCategory] {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .getNewsCategoryNameList)
    if !path.isEmpty {
      try transaction.setFieldPath(type: .newsPath, val: path)
    }

    let reply = try await self.sendTransaction(transaction)

    // Without any that are cut short.
    return reply.getFieldList(type: .newsCategoryListData15).compactMap { field in
      guard var category = field.getNewsCategory() else {
        return nil
      }
      category.path = path + [category.name]
      return category
    }
  }

  /// Get news articles in a category
  ///
  /// - Parameter path: Category path
  /// - Returns: Array of news articles
  public func getNewsArticles(path: [String] = []) async throws -> [HotlineNewsArticle] {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .getNewsArticleNameList)
    if !path.isEmpty {
      try transaction.setFieldPath(type: .newsPath, val: path)
    }

    let reply = try await self.sendTransaction(transaction)

    guard let newsList = reply.getField(type: .newsArticleListData)?.getNewsList() else {
      return []
    }

    return newsList.articles.map { article in
      var a = article
      a.path = path
      return a
    }
  }

  /// Get the content of a news article
  ///
  /// - Parameters:
  ///   - id: Article ID
  ///   - path: Category path
  ///   - flavor: Content flavor (default: "text/plain")
  /// - Returns: Article content as string
  public func getNewsArticle(id: UInt32, path: [String], flavor: String = "text/plain") async throws -> String? {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .getNewsArticleData)
    try transaction.setFieldPath(type: .newsPath, val: path)
    transaction.setFieldUInt32(type: .newsArticleID, val: id)
    transaction.setFieldString(type: .newsArticleDataFlavor, val: flavor, encoding: .ascii)

    let reply = try await self.sendTransaction(transaction)
    return reply.getField(type: .newsArticleData)?.getString()
  }

  /// Post a news article
  ///
  /// - Parameters:
  ///   - title: Article title
  ///   - text: Article body
  ///   - path: Category path
  ///   - parentID: Parent article ID (for replies, default: 0)
  public func postNewsArticle(
    title: String,
    text: String,
    path: [String],
    parentID: UInt32 = 0
  ) async throws {
    guard !path.isEmpty else {
      throw HotlineClientError.invalidResponse
    }

    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .postNewsArticle)
    try transaction.setFieldPath(type: .newsPath, val: path)
    transaction.setFieldUInt32(type: .newsArticleID, val: parentID)
    transaction.setFieldString(type: .newsArticleTitle, val: title)
    transaction.setFieldString(type: .newsArticleDataFlavor, val: "text/plain")
    transaction.setFieldUInt32(type: .newsArticleFlags, val: 0)
    transaction.setFieldString(type: .newsArticleData, val: text)

    try await self.sendTransaction(transaction)
  }

  /// Create a new news folder (bundle) on the server
  ///
  /// - Parameters:
  ///   - name: Folder name
  ///   - path: Parent news path (empty for root)
  public func newNewsFolder(name: String, path: [String] = []) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .newNewsFolder)
    transaction.setFieldString(type: .fileName, val: name)
    if !path.isEmpty {
      try transaction.setFieldPath(type: .newsPath, val: path)
    }

    try await self.sendTransaction(transaction)
  }

  /// Create a new news category on the server
  ///
  /// - Parameters:
  ///   - name: Category name
  ///   - path: Parent news path (empty for root)
  public func newNewsCategory(name: String, path: [String] = []) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .newNewsCategory)
    transaction.setFieldString(type: .newsCategoryName, val: name)
    if !path.isEmpty {
      try transaction.setFieldPath(type: .newsPath, val: path)
    }

    try await self.sendTransaction(transaction)
  }

  /// Delete a news folder or category from the server
  ///
  /// - Parameter path: Full path to the folder or category to delete
  public func deleteNewsItem(path: [String]) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .deleteNewsItem)
    try transaction.setFieldPath(type: .newsPath, val: path)

    try await self.sendTransaction(transaction)
  }

  /// Delete a news article from the server
  ///
  /// - Parameters:
  ///   - id: Article ID
  ///   - path: Category path containing the article
  ///   - recursive: Whether to delete child articles (replies)
  public func deleteNewsArticle(id: UInt32, path: [String], recursive: Bool = true) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .deleteNewsArticle)
    try transaction.setFieldPath(type: .newsPath, val: path)
    transaction.setFieldUInt32(type: .newsArticleID, val: id)
    transaction.setFieldUInt32(type: .newsArticleRecursiveDelete, val: recursive ? 1 : 0)

    try await self.sendTransaction(transaction)
  }

  // MARK: - Message Board

  /// Get message board posts
  ///
  /// - Returns: The posts, the divider's label, if it has one, and the line between posts, when the
  ///   server has one of its own, which new posts come with too.
  public func getMessageBoard() async throws -> (posts: [String], dividerSignature: String?, delimiter: String?) {
    let transaction = HotlineTransaction(id: self.generateTransactionID(), type: .getMessageBoard)
    let reply = try await self.sendTransaction(transaction)

    guard let field = reply.getField(type: .data) else {
      return (posts: [], dividerSignature: nil, delimiter: nil)
    }

    // Split raw bytes on dividers BEFORE decoding, so each post gets
    // decoded individually.  This handles mixed-encoding boards where
    // some posts are UTF-8 and others are Mac OS Roman.
    return Self.parseMessageBoardData(Data(field.data))
  }

  /// Split raw message board bytes into individual posts, decoding each
  /// post separately so mixed-encoding boards are handled correctly.
  /// Returns the posts, the divider signature label (if any), and the line between posts when it's
  /// one the server has of its own.
  static func parseMessageBoardData(_ data: Data) -> (posts: [String], dividerSignature: String?, delimiter: String?) {
    if data.isEmpty { return (posts: [], dividerSignature: nil, delimiter: nil) }

    // Split raw bytes on line endings (\r, \r\n)
    let lines = Self.splitRawLines(data)

    // Find the canonical divider character and label for this board.
    // All real dividers on a server use the same separator char.
    let canonical = Self.findCanonicalDivider(in: lines)
    let divisions = Self.divisions(of: lines, canonicalChar: canonical?.char)

    var posts: [String] = []
    var currentPostBytes = Data()
    func endPost() {
      if let post = Self.decodePostBytes(currentPostBytes) {
        posts.append(post)
      }
      currentPostBytes = Data()
    }

    for (index, line) in lines.enumerated() {
      if divisions.dividers.contains(index) {
        endPost()
        continue
      }
      if divisions.postStarts.contains(index) {
        endPost()
      }
      if !currentPostBytes.isEmpty {
        currentPostBytes.append(0x0A)
      }
      currentPostBytes.append(contentsOf: line)
    }

    // Capture trailing post after last divider
    endPost()

    return (posts: posts, dividerSignature: divisions.usesCanonical ? canonical?.label : nil, delimiter: divisions.delimiter)
  }

  /// Which of a board's lines are between its posts, and which start them, as best as can be told,
  /// and failing that, none, and the board is shown as it is, as one piece of text:
  /// - Dividers of separators (_ - = ~ *), in the board's most common one, as servers draw them, but
  ///   when the lines before its posts' "From name (date):" lines say better.
  /// - The line before nearly every "From" line, whatever it is, as a server can have its own, like
  ///   Mobius's NewsDelimiter.
  /// - With nothing between posts, the "From" lines themselves, each starting a post.
  private static func divisions(of lines: [Data], canonicalChar: UInt8?) -> (dividers: Set<Int>, postStarts: Set<Int>, usesCanonical: Bool, delimiter: String?) {
    let canonical = canonicalChar.map { char in Set(lines.indices.filter { Self.classifyDividerLine(lines[$0])?.leadChar == char }) } ?? []
    let headers = lines.indices.filter { Self.isMessageBoardHeaderLine(lines[$0]) }

    // The line before each "From" line, but one at the top, and how often each is.
    var before: [Data: (count: Int, first: Int)] = [:]
    var gaps = 0
    var canonicalBefore = 0
    for header in headers {
      guard let previous = lines[..<header].lastIndex(where: { !Self.isBlankLine($0) }) else {
        continue
      }
      gaps += 1
      if canonical.contains(previous) {
        canonicalBefore += 1
      }
      // Another post's "From" line, with nothing between them.
      if Self.isMessageBoardHeaderLine(lines[previous]) {
        continue
      }
      before[Self.trimmedLine(lines[previous]), default: (count: 0, first: previous)].count += 1
    }

    // A line of the server's own, before at least 4 in 5 of them, and before both of two only if
    // it's no words, like a signature would be.
    let learned = before.max { $0.value.count != $1.value.count ? $0.value.count < $1.value.count : $0.value.first > $1.value.first }
    if let (line, tally) = learned, tally.count > canonicalBefore,
       tally.count >= 2 ? tally.count * 5 >= gaps * 4 : gaps == 1 && !Self.hasLettersOrDigits(line) {
      let dividers = Set(lines.indices.filter { Self.trimmedLine(lines[$0]) == line })
      return (dividers, [], false, line.readString(at: 0, length: line.count))
    }
    if !canonical.isEmpty {
      return (canonical, [], true, nil)
    }
    if headers.count >= 2 {
      return ([], Set(headers), false, nil)
    }
    return ([], [], false, nil)
  }

  /// Whether a line of a board's bytes is a post's "From name (date):" line.
  private static func isMessageBoardHeaderLine(_ line: Data) -> Bool {
    guard line.starts(with: "From".utf8), let string = line.readString(at: 0, length: line.count) else {
      return false
    }
    return Self.messageBoardHeader(in: Substring(string)) != nil
  }

  /// Whether a line of a board's bytes is empty, or only spaces and tabs.
  private static func isBlankLine(_ line: Data) -> Bool {
    line.allSatisfy { $0 == 0x20 || $0 == 0x09 }
  }

  /// A line of a board's bytes without the spaces and tabs around it.
  private static func trimmedLine(_ line: Data) -> Data {
    guard let first = line.firstIndex(where: { $0 != 0x20 && $0 != 0x09 }),
          let last = line.lastIndex(where: { $0 != 0x20 && $0 != 0x09 }) else {
      return Data()
    }
    return Data(line[first...last])
  }

  /// Whether a line of a board's bytes has letters or digits in it.
  private static func hasLettersOrDigits(_ line: Data) -> Bool {
    line.contains { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }
  }

  /// The name and date in a post's first line, "From name (date):", as the pattern
  /// `^From\s+(.+)\s*\(([^)]+)\)\s*:?\s*$` finds them, with the same results, in one pass. The
  /// pattern took minutes on a line of a few thousand spaces, which anyone posting could write.
  static func messageBoardHeader(in line: Substring) -> (name: String, date: String)? {
    let characters = Array(line)
    let count = characters.count
    guard count > 4, characters[0] == "F", characters[1] == "r", characters[2] == "o", characters[3] == "m" else {
      return nil
    }

    // The spaces after "From", one or more.
    var spaces = 0
    while 4 + spaces < count, characters[4 + spaces].isWhitespace {
      spaces += 1
    }
    guard spaces > 0 else {
      return nil
    }

    // The date's ")", the last one, with nothing after it but spaces and a colon.
    guard let close = characters.lastIndex(of: ")") else {
      return nil
    }
    var end = close + 1
    while end < count, characters[end].isWhitespace {
      end += 1
    }
    if end < count, characters[end] == ":" {
      end += 1
    }
    while end < count, characters[end].isWhitespace {
      end += 1
    }
    guard end == count else {
      return nil
    }
    // Its "(", after any ")" before it, with something between them.
    let earliest = (characters[..<close].lastIndex(of: ")") ?? -1) + 1
    let date = { (opening: Int) in String(characters[(opening + 1)..<close]) }

    // The name, after all the spaces, up to the last "(" it can reach, where it goes as far as it
    // can: to the "(", or to a line break, from which there's only spaces to the "(".
    let nameStart = 4 + spaces
    let lineBreak = { (start: Int) in characters[start...].firstIndex(where: \.isNewline) ?? count }
    if nameStart < count {
      let nameEnd = lineBreak(nameStart)
      var opening = close - 2
      while opening > nameStart, opening >= earliest {
        if characters[opening] == "(" {
          var spacesBefore = opening
          while spacesBefore > 0, characters[spacesBefore - 1].isWhitespace {
            spacesBefore -= 1
          }
          if spacesBefore <= nameEnd {
            return (String(characters[nameStart..<min(opening, nameEnd)]), date(opening))
          }
        }
        opening -= 1
      }
    }

    // Or the "(" right after the spaces, with the name the spaces it can have of them: all but the
    // first one, or as many after it as there are before a line break.
    guard nameStart < count, nameStart <= close - 2, nameStart >= earliest, characters[nameStart] == "(" else {
      return nil
    }
    for taken in stride(from: spaces - 1, through: 1, by: -1) where !characters[4 + taken].isNewline {
      return (String(characters[(4 + taken)..<min(nameStart, lineBreak(4 + taken))]), date(nameStart))
    }
    return nil
  }

  /// Whether a line of a post is a divider, as servers draw between posts, as the pattern
  /// `^[ \t]*([_\-=~*]{15,}|[_\-=~*]{5,}.+[_\-=~*]{5,})[ \t]*$` finds them, with the same results,
  /// in one pass. The pattern took seconds on a line of a few hundred dashes, and minutes on a few
  /// thousand, which anyone posting could write.
  static func isMessageBoardDivider(_ line: Substring) -> Bool {
    let separators: Set<Character> = ["_", "-", "=", "~", "*"]
    let isBlank = { (character: Character) in character == " " || character == "\t" }
    guard let first = line.firstIndex(where: { !isBlank($0) }),
          let last = line.lastIndex(where: { !isBlank($0) }) else {
      return false
    }
    let trimmed = line[first...last]
    let leading = trimmed.prefix(while: { separators.contains($0) }).count
    guard leading >= 5 else {
      return false
    }
    // All separators: 15 or more, or 11, as 5, then anything, then 5.
    let total = trimmed.count
    if leading == total {
      return total >= 11
    }
    // 5 or more at each end, with anything but a line break between them.
    let trailing = trimmed.reversed().prefix(while: { separators.contains($0) }).count
    return trailing >= 5 && !trimmed.dropFirst(leading).dropLast(trailing).contains(where: \.isNewline)
  }

  /// Split message board text (already decoded) into individual posts.
  /// Used by handleNewsPost which receives already-decoded strings.
  private static let dividerRegex = /^[ \t]*([_\-=~*]{15,}|[_\-=~*]{5,}.+[_\-=~*]{5,})[ \t]*$/
  private static let dividerLeadCharRegex = /^[ \t]*([_\-=~*])/

  static func parseMessageBoard(_ text: String) -> (posts: [String], dividerSignature: String?) {
    let normalized = text.replacing(/\r\n?/, with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)

    // Find the canonical divider character and label for this board.
    let canonical = Self.findCanonicalDivider(in: lines)
    let canonicalChar = canonical?.char

    var posts: [String] = []
    var currentLines: [Substring] = []

    for line in lines {
      if line.wholeMatch(of: Self.dividerRegex) != nil,
         let m = line.firstMatch(of: Self.dividerLeadCharRegex),
         m.1.first == canonicalChar {
        let postText = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !postText.isEmpty {
          posts.append(postText)
        }
        currentLines = []
      } else {
        currentLines.append(line)
      }
    }

    let lastPost = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    if !lastPost.isEmpty {
      posts.append(lastPost)
    }

    return (posts: posts, dividerSignature: canonical?.label)
  }

  // MARK: - Message Board Byte Helpers

  /// Split raw data on \r and \r\n line endings, returning each line as Data.
  private static func splitRawLines(_ data: Data) -> [Data] {
    var lines: [Data] = []
    var start = data.startIndex
    var i = data.startIndex

    while i < data.endIndex {
      if data[i] == 0x0D { // \r
        lines.append(data[start..<i])
        // Skip \n if \r\n
        let next = data.index(after: i)
        if next < data.endIndex && data[next] == 0x0A {
          i = data.index(after: next)
        } else {
          i = next
        }
        start = i
      } else {
        i = data.index(after: i)
      }
    }

    // Remaining bytes after last line ending
    if start < data.endIndex {
      lines.append(data[start..<data.endIndex])
    }

    return lines
  }

  /// A divider's signature: the leading separator character used,
  /// plus any embedded label text (e.g. "higher intellect" from
  /// `___ [ higher intellect ] ___`).
  /// Servers use a consistent divider style, so we match against
  /// whichever character appears most often across all divider lines.
  struct DividerInfo {
    let leadChar: UInt8
    let label: String?
  }

  /// Check if a line of raw bytes is a divider. Returns the divider's
  /// signature if it is, or nil if not.
  private static func classifyDividerLine(_ line: Data) -> DividerInfo? {
    let separators: Set<UInt8> = [0x5F, 0x2D, 0x3D, 0x7E, 0x2A] // _ - = ~ *
    let whitespace: Set<UInt8> = [0x20, 0x09] // space, tab

    // Trim leading/trailing whitespace
    let bytes = Array(line)
    let start = bytes.firstIndex(where: { !whitespace.contains($0) }) ?? bytes.count
    let end = (bytes.lastIndex(where: { !whitespace.contains($0) }) ?? -1) + 1
    guard start < end else { return nil }
    let trimmed = bytes[start..<end]
    guard let leadChar = trimmed.first, separators.contains(leadChar) else { return nil }

    // All separators, 15+ long — pure divider, no label
    if trimmed.count >= 15 && trimmed.allSatisfy({ separators.contains($0) }) {
      return DividerInfo(leadChar: leadChar, label: nil)
    }

    // 5+ separators on each side with anything between
    var leadCount = 0
    for byte in trimmed {
      if separators.contains(byte) { leadCount += 1 } else { break }
    }
    var trailCount = 0
    for byte in trimmed.reversed() {
      if separators.contains(byte) { trailCount += 1 } else { break }
    }
    // Only separators takes 11, as 5, one, and 5, as it does in new posts, so a short underline, in
    // a drawing or under a signature, stays in its post rather than splitting it in two.
    let onlySeparators = leadCount == trimmed.count
    if leadCount >= 5 && trailCount >= 5 && (!onlySeparators || trimmed.count >= 11) {
      // Extract the label text between the separator runs
      let labelBytes = trimmed.dropFirst(leadCount).dropLast(trailCount)
      let labelData = Data(labelBytes)
      let label = labelData.readString(at: 0, length: labelData.count)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return DividerInfo(leadChar: leadChar, label: label?.isEmpty == true ? nil : label)
    }

    return nil
  }

  /// Find the canonical divider character by picking the most common
  /// leading separator character across all divider lines.
  /// Also returns the first label found among matching dividers.
  private static func findCanonicalDivider(in lines: [Data]) -> (char: UInt8, label: String?)? {
    var counts: [UInt8: Int] = [:]
    var order: [UInt8: Int] = [:]  // first-seen index for tiebreaking
    var labels: [UInt8: String] = [:]
    for line in lines {
      if let info = classifyDividerLine(line) {
        if order[info.leadChar] == nil {
          order[info.leadChar] = order.count
        }
        counts[info.leadChar, default: 0] += 1
        if let label = info.label, labels[info.leadChar] == nil {
          labels[info.leadChar] = label
        }
      }
    }
    // Pick the most common separator char; break ties by first occurrence.
    guard let best = counts.max(by: {
      $0.value != $1.value ? $0.value < $1.value : (order[$0.key] ?? 0) > (order[$1.key] ?? 0)
    }) else { return nil }
    return (char: best.key, label: labels[best.key])
  }

  /// String-based variant: find canonical divider character and label.
  private static func findCanonicalDivider(in lines: [Substring]) -> (char: Character, label: String?)? {
    let separators: Set<Character> = ["_", "-", "=", "~", "*"]
    var counts: [Character: Int] = [:]
    var order: [Character: Int] = [:]  // first-seen index for tiebreaking
    var labels: [Character: String] = [:]

    let pureDivider = /^[ \t]*([_\-=~*]{15,})[ \t]*$/
    let decoratedDivider = /^[ \t]*([_\-=~*]{5,})(.+?)[_\-=~*]{5,}[ \t]*$/

    for line in lines {
      let leadChar: Character?
      var lineLabel: String? = nil
      if let m = line.wholeMatch(of: pureDivider) {
        leadChar = m.1.first
      } else if let m = line.wholeMatch(of: decoratedDivider) {
        leadChar = m.1.first
        lineLabel = String(m.2).trimmingCharacters(in: .whitespacesAndNewlines)
        if lineLabel?.isEmpty == true { lineLabel = nil }
      } else {
        leadChar = nil
      }
      if let c = leadChar, separators.contains(c) {
        if order[c] == nil {
          order[c] = order.count
        }
        counts[c, default: 0] += 1
        if let label = lineLabel, labels[c] == nil {
          labels[c] = label
        }
      }
    }
    // Pick the most common separator char; break ties by first occurrence.
    guard let best = counts.max(by: {
      $0.value != $1.value ? $0.value < $1.value : (order[$0.key] ?? 0) > (order[$1.key] ?? 0)
    }) else { return nil }
    return (char: best.key, label: labels[best.key])
  }

  /// Decode a post's raw bytes into a string, trimming whitespace.
  /// Returns nil if the bytes are empty after trimming.
  private static func decodePostBytes(_ data: Data) -> String? {
    guard !data.isEmpty,
          let str = data.readString(at: 0, length: data.count) else {
      return nil
    }
    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// Pattern matching a "From" header line: `From <name> (<date>)`
  /// Used to validate divider lines — only split when followed by a real
  /// header, not body text that happens to start with "From ".
  private static let fromHeaderPattern = /^From\s+\S.*\([^)]+\)/

  /// Check whether the next non-empty line after `index` looks like a
  /// "From" header, or there is no more content after the line.
  /// Used to validate that a divider line is a real post separator rather
  /// than ASCII art or decorative content.
  private static func nextNonEmptyLineIsHeader(in lines: [Data], after index: Int) -> Bool {
    for j in (index + 1)..<lines.count {
      let line = lines[j]
      if line.isEmpty || line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
        continue
      }
      // Decode as UTF-8, then Mac OS Roman for classic clients with
      // non-ASCII usernames.
      guard let str = String(data: line, encoding: .utf8)
              ?? String(data: line, encoding: .macOSRoman) else {
        return false
      }
      return str.firstMatch(of: fromHeaderPattern) != nil
    }
    // No more content after this divider — treat as a real trailing divider.
    return true
  }

  /// String-based variant of the header check.
  private static func nextNonEmptyLineIsHeader(in lines: [Substring], after index: Int) -> Bool {
    for j in (index + 1)..<lines.count {
      let line = lines[j]
      if line.allSatisfy(\.isWhitespace) {
        continue
      }
      return line.firstMatch(of: fromHeaderPattern) != nil
    }
    // No more content after this divider — treat as a real trailing divider.
    return true
  }

  /// Post to the message board
  ///
  /// - Parameter text: Message text
  public func postMessageBoard(_ text: String) async throws {
    guard !text.isEmpty else { return }
    // As much as a field can hold, which a longer post would have been cut short to.
    guard text.utf8.count <= HotlineTransactionField.maximumDataSize else {
      throw HotlineClientError.tooLong
    }

    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .oldPostNews)
    // With the line breaks Hotline has, as messages are sent.
    transaction.setFieldString(type: .data, val: text.convertingLineEndings(to: .cr), encoding: .macOSRoman)

    // Waited for, as a server can turn a post away, as too long, or too soon after the last, and
    // says why, which would otherwise be lost, along with the post.
    try await self.sendTransaction(transaction)
  }

  // MARK: - Administration

  /// Get list of user accounts (requires admin access)
  ///
  /// - Returns: Array of user accounts sorted by login
  public func getAccounts() async throws -> [HotlineAccount] {
    let transaction = HotlineTransaction(id: self.generateTransactionID(), type: .getAccounts)
    let reply = try await self.sendTransaction(transaction)

    let accountFields = reply.getFieldList(type: .data)
    var accounts: [HotlineAccount] = []

    for data in accountFields {
      accounts.append(data.getAcccount())
    }

    accounts.sort { $0.name < $1.name }

    return accounts
  }

  /// Create a new user account (requires admin access)
  ///
  /// - Parameters:
  ///   - name: Display name for the user
  ///   - login: Login username
  ///   - password: Optional password (nil for no password)
  ///   - access: Access permissions bitmask
  public func createUser(name: String, login: String, password: String?, access: UInt64) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .newUser)

    transaction.setFieldString(type: .userName, val: name)
    transaction.setFieldEncodedString(type: .userLogin, val: login)
    transaction.setFieldUInt64(type: .userAccess, val: access)

    if let password {
      transaction.setFieldEncodedString(type: .userPassword, val: password)
    }

    try await self.sendTransaction(transaction)
  }

  /// Update an existing user account (requires admin access)
  ///
  /// - Parameters:
  ///   - name: Display name for the user
  ///   - login: Current login username
  ///   - newLogin: New login username (nil to keep current)
  ///   - password: Password update - nil to keep current, "" to remove, or new password string
  ///   - access: Access permissions bitmask
  public func setUser(name: String, login: String, newLogin: String?, password: String?, access: UInt64) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .setUser)
    transaction.setFieldString(type: .userName, val: name)
    transaction.setFieldUInt64(type: .userAccess, val: access)

    if let newLogin {
      transaction.setFieldEncodedString(type: .data, val: login)
      transaction.setFieldEncodedString(type: .userLogin, val: newLogin)
    } else {
      transaction.setFieldEncodedString(type: .userLogin, val: login)
    }

    // Password field handling:
    // - nil: Keep current password (send zero byte)
    // - "": Remove password (omit field)
    // - other: Set new password
    if password == nil {
      transaction.setFieldUInt8(type: .userPassword, val: 0)
    }
    else if password == "" {
      // Don't add password to transaction (password will be removed)
    }
    else {
      transaction.setFieldEncodedString(type: .userPassword, val: password!)
    }

    try await self.sendTransaction(transaction)
  }

  /// Delete a user account (requires admin access)
  ///
  /// - Parameter login: Login username to delete
  public func deleteUser(login: String) async throws {
    var transaction = HotlineTransaction(id: self.generateTransactionID(), type: .deleteUser)
    transaction.setFieldEncodedString(type: .userLogin, val: login)

    try await self.sendTransaction(transaction)
  }

  // MARK: - Banners

  /// Request to download the server banner image
  ///
  /// - Returns: Tuple of (referenceNumber, transferSize) for the banner download
  /// - Throws: HotlineClientError if not connected or server doesn't support banners
  public func downloadBanner() async throws -> (referenceNumber: UInt32, transferSize: UInt32)? {
    let transaction = HotlineTransaction(id: self.generateTransactionID(), type: .downloadBanner)
    let reply = try await self.sendTransaction(transaction)

    guard
      let transferSize = reply.transferSize,
      let transferReferenceField = reply.getField(type: .referenceNumber),
      let referenceNumber = transferReferenceField.getUInt32()
    else {
      return nil
    }

    return (referenceNumber, transferSize)
  }

  // MARK: - Transfers

  /// Request to download a file
  ///
  /// - Parameters:
  ///   - name: File name to download
  ///   - path: Directory path containing the file
  ///   - preview: If true, request preview mode (smaller transfer)
  ///   - dataOffset: Where in the data fork to start, as when resuming a download, so the transfer
  ///     sends only what's after it
  /// - Returns: Tuple of (referenceNumber, transferSize, fileSize, waitingCount) for the download
  public func downloadFile(name: String, path: [String], preview: Bool = false, dataOffset: Int = 0) async throws -> (referenceNumber: UInt32, transferSize: UInt32, fileSize: Int, waitingCount: Int)? {
    var transaction = try self.fileRequest(.downloadFile, name: name, path: path)

    if preview {
      transaction.setFieldUInt32(type: .fileTransferOptions, val: 2)
    }

    // How much of each fork there already is, which the server starts after.
    if dataOffset > 0 {
      transaction.setFieldData(type: .fileResumeData, val: HotlineFileResumeData(dataOffset: UInt32(clamping: dataOffset)).data())
    }

    let reply = try await self.sendTransaction(transaction)

    guard
      let transferSize = reply.transferSize,
      let transferReferenceField = reply.getField(type: .referenceNumber),
      let referenceNumber = transferReferenceField.getUInt32()
    else {
      return nil
    }

    let fileSize = reply.getField(type: .fileSize)?.getInteger() ?? Int(transferSize)
    let waitingCount = reply.getField(type: .waitingCount)?.getInteger() ?? 0

    return (referenceNumber, transferSize, fileSize, waitingCount)
  }

  /// Request to download a folder
  ///
  /// - Parameters:
  ///   - name: Folder name to download
  ///   - path: Directory path containing the folder
  /// - Returns: Tuple of (referenceNumber, transferSize, itemCount, waitingCount) for the download
  public func downloadFolder(name: String, path: [String]) async throws -> (referenceNumber: UInt32, transferSize: UInt32, itemCount: Int, waitingCount: Int)? {
    let transaction = try self.fileRequest(.downloadFolder, name: name, path: path)

    let reply = try await self.sendTransaction(transaction)

    guard
      let transferSize = reply.transferSize,
      let transferReferenceField = reply.getField(type: .referenceNumber),
      let referenceNumber = transferReferenceField.getUInt32()
    else {
      return nil
    }

    let itemCount = reply.getField(type: .folderItemCount)?.getInteger() ?? 0
    let waitingCount = reply.getField(type: .waitingCount)?.getInteger() ?? 0

    return (referenceNumber, transferSize, itemCount, waitingCount)
  }

  /// Uploads a file to the server
  /// - Parameters:
  ///   - name: File name to upload
  ///   - path: Directory path where the file should be uploaded
  ///   - size: How big it is as it's sent, which servers check they have room for
  ///   - resuming: Whether to pick up the part of it the server has, from an upload of it that
  ///     didn't finish
  /// - Returns: Reference number for the upload transfer, and how much of the file the server has
  ///   already, when it's picking one up
  public func uploadFile(name: String, path: [String], size: UInt32, resuming: Bool = false) async throws -> (referenceNumber: UInt32, resume: HotlineFileResumeData?)? {
    let transaction = try Self.uploadFileRequest(id: self.generateTransactionID(), name: name, path: path, size: size, resuming: resuming)

    let reply = try await self.sendTransaction(transaction)

    guard
      let transferReferenceField = reply.getField(type: .referenceNumber),
      let referenceNumber = transferReferenceField.getUInt32()
    else {
      return nil
    }

    // A server with none of it to pick up from takes all of it, as Mobius does.
    let resume = resuming ? reply.getField(type: .fileResumeData).flatMap { HotlineFileResumeData(from: $0.data) } : nil
    return (referenceNumber, resume)
  }

  /// What asks to upload a file, as the 1.9 client asks: its name and folder, and how big it is, or,
  /// picking up one that didn't finish, transfer option 1 instead.
  static func uploadFileRequest(id: UInt32, name: String, path: [String], size: UInt32, resuming: Bool) throws -> HotlineTransaction {
    var transaction = HotlineTransaction(id: id, type: .uploadFile)
    transaction.setFieldString(type: .fileName, val: name)
    try transaction.setFieldPath(type: .filePath, val: path)
    if resuming {
      transaction.setFieldUInt32(type: .fileTransferOptions, val: 1)
    } else {
      transaction.setFieldUInt32(type: .transferSize, val: size)
    }
    return transaction
  }

  /// Request to upload a folder
  ///
  /// - Parameters:
  ///   - name: Folder name to upload
  ///   - path: Directory path where the folder should be uploaded
  ///   - resuming: Whether it's going into a folder of the same name the server has, as from an
  ///     upload of it that didn't finish. Classic servers turn the upload away otherwise, and with
  ///     it, skip what they have, and pick up any file they have part of.
  /// - Returns: Reference number for the upload transfer
  public func uploadFolder(name: String, path: [String], fileCount: UInt32, totalSize: UInt32, resuming: Bool = false) async throws -> UInt32? {
    print("HotlineClient: uploadFolder request - name='\(name)', path=\(path), fileCount=\(fileCount), totalSize=\(totalSize)")

    let transaction = try Self.uploadFolderRequest(id: self.generateTransactionID(), name: name, path: path, fileCount: fileCount, totalSize: totalSize, resuming: resuming)

    let reply = try await self.sendTransaction(transaction)

    guard
      let transferReferenceField = reply.getField(type: .referenceNumber),
      let referenceNumber = transferReferenceField.getUInt32()
    else {
      return nil
    }

    return referenceNumber
  }

  /// What asks to upload a folder: its name and where it goes, how big it is all told and how many
  /// items it has, and transfer option 1 when it's going into one the server has.
  static func uploadFolderRequest(id: UInt32, name: String, path: [String], fileCount: UInt32, totalSize: UInt32, resuming: Bool) throws -> HotlineTransaction {
    var transaction = HotlineTransaction(id: id, type: .uploadFolder)
    transaction.setFieldString(type: .fileName, val: name)
    try transaction.setFieldPath(type: .filePath, val: path)
    transaction.setFieldUInt32(type: .transferSize, val: totalSize)
    transaction.setFieldUInt16(type: .folderItemCount, val: UInt16(truncatingIfNeeded: fileCount))
    if resuming {
      transaction.setFieldUInt32(type: .fileTransferOptions, val: 1)
    }
    return transaction
  }

  /// Tells the server a download that's waiting in its line isn't wanted any more, so it can let
  /// the next one go. Servers older than 1.8.2 don't know it, and Mobius doesn't answer it, so
  /// nothing waits for an answer.
  public func killDownload(reference: UInt32) async {
    guard self.serverVersion >= 182 else {
      return
    }
    try? await self.send(Self.killDownloadRequest(id: self.generateTransactionID(), reference: reference))
  }

  /// What says a download isn't wanted: its reference number
  static func killDownloadRequest(id: UInt32, reference: UInt32) -> HotlineTransaction {
    var transaction = HotlineTransaction(id: id, type: .killDownload)
    transaction.setFieldUInt32(type: .referenceNumber, val: reference)
    return transaction
  }
}
