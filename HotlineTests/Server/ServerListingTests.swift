import Foundation
import Network
import NetSocket
import os
import Testing
@testable import Hotline

/// Being found: on trackers, and on the network with Bonjour.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ServerListingTests {
  @Test func trackerPacketsAreWhatMobiusSends() {
    let listing = HotlineTrackerRegistrar.Listing(port: 5500, users: 3, encryptedPort: 5600, name: "Rusty", description: "Café chat")
    var expected = Data([0x00, 0x01, 0x15, 0x7C, 0x00, 0x03, 0x15, 0xE0, 0x01, 0x02, 0x03, 0x04])
    expected.append(5)
    expected.append(contentsOf: Array("Rusty".utf8))
    expected.append(9)
    expected.append(contentsOf: Array("Caf".utf8) + [0x8E] + Array(" chat".utf8))
    expected.append(2)
    expected.append(contentsOf: Array("pw".utf8))
    #expect(HotlineTrackerRegistrar.packet(for: listing, passID: 0x0102_0304, password: "pw") == expected)
  }

  @Test func trackerTextIsMacRomanWhenItCanBeAndCutAtAWholeCharacter() {
    #expect(HotlineTrackerRegistrar.trackerText("Café") == Array("Caf".utf8) + [0x8E])
    #expect(HotlineTrackerRegistrar.trackerText("Chat 💬") == Array("Chat 💬".utf8))
    // With the emoji it's UTF-8, two bytes an "é", so the 128th of them would straddle the limit.
    let long = String(repeating: "é", count: 200) + "💬"
    let cut = HotlineTrackerRegistrar.trackerText(long)
    #expect(cut.count == 254)
    #expect(String(validating: cut, as: UTF8.self) == String(repeating: "é", count: 127))
  }

  @Test func serversAreListedOnEveryTrackerAndKeptListed() async throws {
    let first = try await FakeTracker.start()
    let second = try await FakeTracker.start()
    defer { first.stop(); second.stop() }

    let local = try await LocalServer.start(trackerTiming: (.milliseconds(400), .milliseconds(100))) {
      $0.name = "Rusty"
      $0.description = "Old Mac stuff"
      $0.listsOnTrackers = true
      $0.trackers = [.init(host: "127.0.0.1", port: first.port), .init(host: "127.0.0.1", port: second.port)]
    }
    defer { Task { await local.stop() } }

    // Straight away, with no one on.
    for tracker in [first, second] {
      let packet = try #require(await eventually { tracker.packets.first })
      #expect(packet.read(UInt16.self, at: 2, endian: .big) == local.port)
      #expect(packet.read(UInt16.self, at: 4, endian: .big) == 0)
      #expect(packet.read(UInt16.self, at: 6, endian: .big) == 0)
      #expect(packet.dropFirst(12).first == 5)
    }

    // Shortly after someone joins.
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let updated = await eventually { first.packets.last { $0.read(UInt16.self, at: 4, endian: .big) == 1 } }
    #expect(updated != nil)

    // And again and again, with the same pass ID, so they're known to be one server.
    let count = first.packets.count
    #expect(await eventually { first.packets.count >= count + 2 ? true : nil } == true)
    #expect(Set(first.packets.map { $0.read(UInt32.self, at: 8, endian: .big) }).count == 1)
  }

  @Test func trackersStopHearingFromAStoppedServer() async throws {
    let tracker = try await FakeTracker.start()
    defer { tracker.stop() }
    let local = try await LocalServer.start(trackerTiming: (.milliseconds(200), .milliseconds(50))) {
      $0.listsOnTrackers = true
      $0.trackers = [.init(host: "127.0.0.1", port: tracker.port)]
    }
    #expect(await eventually { tracker.packets.first } != nil)
    await local.stop()
    try await Task.sleep(for: .milliseconds(100))
    let count = tracker.packets.count
    try await Task.sleep(for: .milliseconds(600))
    #expect(tracker.packets.count == count)
  }

  @Test func bonjourSaysTheEncryptedPortOnlyWhenThereIsOne() async throws {
    let name = "Hotline Test \(UInt16.random(in: 1000...9999))"
    let browser = HotlineBrowser()
    defer { browser.stop() }

    let plain = try await LocalServer.start { configuration in
      configuration.name = name
      configuration.advertisesOnNetwork = true
    }
    #expect(await eventually(within: .seconds(10)) { browser.records[name].map { $0["tlsport"] == nil } } == true)
    await plain.stop()
    #expect(await eventually(within: .seconds(10)) { browser.records[name] == nil ? true : nil } == true)

    let folder = FileManager.default.temporaryDirectory.appending(component: "Identity-\(UUID())")
    let label = "Hotline Server Test \(UUID())"
    defer {
      HotlineServerIdentity.removeFromKeychain(label: label)
      try? FileManager.default.removeItem(at: folder)
    }
    let identity = try HotlineServerIdentity.load(from: folder, name: name, label: label)
    let encrypted = try await LocalServer.start(identity: identity) { configuration in
      configuration.name = name
      configuration.advertisesOnNetwork = true
    }
    defer { Task { await encrypted.stop() } }
    let tlsPort = String(encrypted.configuration.encryption.port)
    #expect(await eventually(within: .seconds(10)) { browser.records[name]?["tlsport"] } == tlsPort)

    // A rename shows under the new name.
    var renamed = encrypted.configuration
    renamed.name = name + " Renamed"
    try await encrypted.server.update(renamed)
    #expect(await eventually(within: .seconds(10)) { browser.records[name + " Renamed"]?["tlsport"] } == tlsPort)
  }
}

/// A tracker that keeps every packet servers send it, on this Mac.
final class FakeTracker: Sendable {
  let port: UInt16
  private let listener: NWListener
  private let received: OSAllocatedUnfairLock<[Data]>

  private init(port: UInt16, listener: NWListener, received: OSAllocatedUnfairLock<[Data]>) {
    self.port = port
    self.listener = listener
    self.received = received
  }

  static func start() async throws -> FakeTracker {
    let parameters = NWParameters.udp
    parameters.requiredInterfaceType = .loopback
    let listener = try NWListener(using: parameters, on: .any)
    let received = OSAllocatedUnfairLock<[Data]>(initialState: [])
    let queue = DispatchQueue(label: "FakeTracker")
    listener.newConnectionHandler = { connection in
      @Sendable func receive() {
        connection.receiveMessage { data, _, _, error in
          if let data, !data.isEmpty {
            received.withLock { $0.append(data) }
          }
          if error == nil {
            receive()
          }
        }
      }
      connection.start(queue: queue)
      receive()
    }
    let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
      let pending = OSAllocatedUnfairLock<CheckedContinuation<UInt16, Error>?>(initialState: continuation)
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          let port = listener.port?.rawValue ?? 0
          pending.withLock { pending in defer { pending = nil }; return pending }?.resume(returning: port)
        case .failed(let error):
          pending.withLock { pending in defer { pending = nil }; return pending }?.resume(throwing: error)
        default:
          break
        }
      }
      listener.start(queue: queue)
    }
    return FakeTracker(port: port, listener: listener, received: received)
  }

  var packets: [Data] {
    self.received.withLock { $0 }
  }

  func stop() {
    self.listener.cancel()
  }
}

/// Browses for Hotline servers on this Mac, keeping each one's TXT record by name.
final class HotlineBrowser: Sendable {
  private let browser: NWBrowser
  private let found = OSAllocatedUnfairLock<[String: [String: String]]>(initialState: [:])

  init() {
    let parameters = NWParameters()
    parameters.requiredInterfaceType = .loopback
    self.browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_hotline._tcp", domain: nil), using: parameters)
    self.browser.browseResultsChangedHandler = { [found] results, _ in
      var records: [String: [String: String]] = [:]
      for result in results {
        guard case .service(let name, _, _, _) = result.endpoint else {
          continue
        }
        if case .bonjour(let txt) = result.metadata {
          records[name] = txt.dictionary
        } else {
          records[name] = [:]
        }
      }
      let snapshot = records
      found.withLock { $0 = snapshot }
    }
    self.browser.start(queue: DispatchQueue(label: "HotlineBrowser"))
  }

  var records: [String: [String: String]] {
    self.found.withLock { $0 }
  }

  func stop() {
    self.browser.cancel()
  }
}
