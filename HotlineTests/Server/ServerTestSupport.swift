import Foundation
import Network
import NetSocket
import os
import Testing
@testable import Hotline

/// A server that only listens on this Mac, with its database in memory, for a test.
struct LocalServer {
  let server: HotlineServer
  let database: HotlineServerDatabase
  let configuration: HotlineServerConfiguration

  var port: UInt16 { self.configuration.port }

  /// Starts one on a free pair of ports, trying others if the first ones are taken.
  ///
  /// - Parameter addresses: Where the server sees connections coming from, for tests of what
  ///   happens to people elsewhere, as all of a test's come from this Mac.
  static func start(
    identity: HotlineServerTLSIdentity? = nil,
    trackerTiming: (interval: Duration, settle: Duration) = (.seconds(300), .seconds(10)),
    addresses: TestAddresses? = nil,
    _ configure: (inout HotlineServerConfiguration) -> Void = { _ in }
  ) async throws -> LocalServer {
    let database = try HotlineServerDatabase(url: nil)
    var lastError: (any Error)?
    for _ in 0..<20 {
      var configuration = HotlineServerConfiguration()
      configuration.reach = .thisMac
      // Taking people from anywhere, as tests have them come from addresses on the internet.
      configuration.internet.isOn = true
      configuration.advertisesOnNetwork = false
      configuration.port = UInt16.random(in: 20_000...45_000)
      configuration.encryption.port = configuration.port + 2
      configure(&configuration)
      let server = HotlineServer(configuration: configuration, database: database, identity: identity, trackerTiming: trackerTiming) { endpoint in
        addresses?.current ?? HotlineServerConnection.address(of: endpoint)
      }
      // No feed's ever fetched from the internet, unless a test says how.
      await server.setFeedFetch { _ in
        throw HotlineServerFeedFailure.unreachable("A test's server doesn't reach the internet.")
      }
      do {
        try await server.start()
        return LocalServer(server: server, database: database, configuration: configuration)
      } catch {
        lastError = error
      }
    }
    throw lastError ?? CancellationError()
  }

  func stop() async {
    await self.server.stop()
  }

  /// Logs in with Hotline's own client, as a guest unless a login's given.
  func connect(name: String = "Tester", icon: UInt16 = 128, login: String = "", password: String = "") async throws -> TestClient {
    let client = try await HotlineClient.connect(
      host: "127.0.0.1", port: self.port, connectTimeout: 5,
      login: HotlineLogin(login: login, password: password, username: name, iconID: icon)
    )
    return await TestClient(client: client)
  }

  /// Logs in as the server's admin, the way this Mac's own Hotline does.
  func connectAsAdmin(name: String = "Host") async throws -> TestClient {
    let (login, password) = await self.server.issueLocalAdminLogin()
    return try await self.connect(name: name, login: login, password: password)
  }

  /// Someone's user ID, once the server has them.
  func userID(of name: String) async throws -> UInt16 {
    try #require(await eventually { await self.server.people().first { $0.name == name }?.id })
  }
}

/// Where a test's server sees new connections coming from: `current`, while it's set, or this Mac.
extension ServerHost {
  /// Stops it, and closes its database, before a test removes its folder, as SQLite takes removing
  /// a database that's open for a bug, and says so.
  func closeForTesting() async {
    await self.stop()
    await self.server?.database.close()
  }
}

final class TestAddresses: Sendable {
  private let address = OSAllocatedUnfairLock<String?>(initialState: nil)

  var current: String? {
    get { self.address.withLock { $0 } }
    set { self.address.withLock { $0 = newValue } }
  }
}

/// Hotline's own client, with everything the server sends it kept for the test to look through.
final class TestClient: Sendable {
  let client: HotlineClient
  let events: EventLog

  init(client: HotlineClient) async {
    self.client = client
    self.events = EventLog(await client.events)
  }

  func disconnect() async {
    await self.client.disconnect()
  }
}

/// Every event a client's been sent, as it comes.
final class EventLog: Sendable {
  private let events = OSAllocatedUnfairLock<[HotlineEvent]>(initialState: [])

  init(_ stream: AsyncStream<HotlineEvent>) {
    let events = self.events
    Task {
      for await event in stream {
        events.withLock { $0.append(event) }
      }
    }
  }

  /// The first event `match` picks something out of, waiting up to `timeout` for it.
  func first<T: Sendable>(within timeout: Duration = .seconds(5), _ match: @escaping @Sendable (HotlineEvent) -> T?) async -> T? {
    await eventually(within: timeout) {
      self.events.withLock { events in
        events.lazy.compactMap(match).first
      }
    }
  }

  /// Whether no event `match` picks out comes within `duration`.
  func none<T: Sendable>(within duration: Duration = .milliseconds(300), _ match: @escaping @Sendable (HotlineEvent) -> T?) async -> Bool {
    try? await Task.sleep(for: duration)
    return self.events.withLock { events in
      events.lazy.compactMap(match).first == nil
    }
  }

  /// How many events so far `match` picks out.
  func count(_ match: @Sendable (HotlineEvent) -> Bool) -> Int {
    self.events.withLock { $0.count(where: match) }
  }

  /// Everything `match` picks out of the events so far, in the order they came.
  func all<T: Sendable>(_ match: @Sendable (HotlineEvent) -> T?) -> [T] {
    self.events.withLock { $0.compactMap(match) }
  }

  func removeAll() {
    self.events.withLock { $0.removeAll() }
  }
}

/// Speaks the protocol by hand, to act like a classic client, or like one that's misbehaving.
actor RawClient {
  let socket: NetSocket
  private var nextID: UInt32 = 1

  init(socket: NetSocket) {
    self.socket = socket
  }

  static func connect(to port: UInt16, config: NetSocket.Config = .init()) async throws -> RawClient {
    RawClient(socket: try await NetSocket.connect(host: "127.0.0.1", port: port, config: config))
  }

  /// Says hello as a Hotline client does, and gives back the server's error code: 0 to come in.
  func handshake() async throws -> UInt32 {
    var hello = Data("TRTPHOTL".utf8)
    hello.append(UInt16(1), endian: .big)
    hello.append(UInt16(2), endian: .big)
    try await self.socket.write(hello)
    let reply = try await self.socket.read(8)
    #expect(reply.prefix(4) == Data("TRTP".utf8))
    return reply.read(UInt32.self, at: 4, endian: .big) ?? .max
  }

  /// Logs in as a classic client of `version` does, with its name in Mac OS Roman, or as
  /// `nameBytes` has it.
  func logIn(version: UInt32 = 190, name: String? = nil, nameBytes: [UInt8]? = nil, icon: UInt16 = 128, login: String = "", password: String = "") async throws -> HotlineTransaction {
    var request = self.transaction(.login)
    request.fields.append(HotlineServerText.obfuscatedField(.userLogin, login, encoding: .macOSRoman))
    request.fields.append(HotlineServerText.obfuscatedField(.userPassword, password, encoding: .macOSRoman))
    request.setFieldUInt16(type: .userIconID, val: icon)
    if let nameBytes {
      request.fields.append(Self.field(.userName, nameBytes))
    } else if let name {
      request.setFieldText(type: .userName, val: name, encoding: .macOSRoman)
    }
    request.setFieldUInt32(type: .versionNumber, val: version)
    return try await self.request(request)
  }

  /// A classic client that's come in and agreed, named as `name` has it, in whatever it writes.
  static func classic(to port: UInt16, named name: [UInt8], config: NetSocket.Config = .init()) async throws -> RawClient {
    let client = try await RawClient.connect(to: port, config: config)
    _ = try await client.handshake()
    _ = try await client.logIn(version: 190, nameBytes: name)
    var agreed = await client.transaction(.agreed)
    agreed.fields.append(Self.field(.userName, name))
    _ = try await client.request(agreed)
    return client
  }

  /// Says something in the chat, in exactly these bytes.
  func chat(_ bytes: [UInt8]) async throws {
    var chat = self.transaction(.sendChat)
    chat.fields.append(Self.field(.data, bytes))
    try await self.send(chat)
  }

  /// The text of the next chat line to come, as the bytes it came in.
  func nextChatLine() async throws -> [UInt8] {
    try await self.receive { $0.type == .chatMessage }.getField(type: .data)?.data ?? []
  }

  static func field(_ type: HotlineTransactionFieldType, _ bytes: [UInt8]) -> HotlineTransactionField {
    HotlineTransactionField(type: type, dataSize: UInt16(bytes.count), data: bytes)
  }

  func transaction(_ type: HotlineTransactionType) -> HotlineTransaction {
    defer { self.nextID += 1 }
    return HotlineTransaction(id: self.nextID, type: type)
  }

  func send(_ transaction: HotlineTransaction) async throws {
    try await self.socket.send(transaction, endian: .big)
  }

  /// Sends a request, and gives back its reply, keeping whatever else comes first.
  func request(_ transaction: HotlineTransaction) async throws -> HotlineTransaction {
    try await self.send(transaction)
    return try await self.receive { $0.isReply == 1 && $0.id == transaction.id }
  }

  private var received: [HotlineTransaction] = []

  /// The next transaction `match` picks out, from what's come already or what comes next.
  func receive(within timeout: Duration = .seconds(5), _ match: @escaping @Sendable (HotlineTransaction) -> Bool) async throws -> HotlineTransaction {
    if let index = self.received.firstIndex(where: match) {
      return self.received.remove(at: index)
    }
    let socket = self.socket
    return try await HotlineServer.within(timeout) { [self] in
      while true {
        let transaction = try await socket.receive(HotlineTransaction.self, endian: .big)
        if match(transaction) {
          return transaction
        }
        await self.keep(transaction)
      }
    }
  }

  private func keep(_ transaction: HotlineTransaction) {
    self.received.append(transaction)
  }

  /// Whether the server has closed the connection, within `timeout`.
  func isClosed(within timeout: Duration = .seconds(3)) async -> Bool {
    let socket = self.socket
    do {
      _ = try await HotlineServer.within(timeout) {
        while true {
          _ = try await socket.read(upTo: 4096)
        }
      }
      return false
    } catch NetSocketError.closed {
      return true
    } catch let error as NetSocketError {
      if case .failed = error { return true }
      return false
    } catch {
      return false
    }
  }

  func close() async {
    await self.socket.close()
  }
}

/// A value once `produce` comes up with one, checking every 20 ms for up to `within`.
func eventually<T: Sendable>(within timeout: Duration = .seconds(5), _ produce: @escaping @Sendable () async -> T?) async -> T? {
  let deadline = ContinuousClock.now + timeout
  while ContinuousClock.now < deadline {
    if let value = await produce() {
      return value
    }
    try? await Task.sleep(for: .milliseconds(20))
  }
  return await produce()
}
