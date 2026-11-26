import CoreGraphics
import Foundation
import ImageIO
import NetSocket
import Testing
import UniformTypeIdentifiers
@testable import Hotline

/// A hosted server's banners: made to fit, sent, and changed in turn.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct HostedBannerTests {
  @Test func stillPicturesFillTheBannerAsJPEGs() throws {
    let banner = try HotlineServerBanners.render(Self.picture(width: 1000, height: 500, encodedAs: .png))
    #expect(banner.kind == .jpeg)
    let source = try #require(CGImageSourceCreateWithData(banner.data as CFData, nil))
    #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.width == 468)
    #expect(image.height == 60)
  }

  @Test func picturesAreCroppedFromTheirMiddle() throws {
    // Tall, blue, with a red band across the middle, which is all that fits.
    let banner = try HotlineServerBanners.render(Self.picture(width: 100, height: 1000, band: true, encodedAs: .png))
    let source = try #require(CGImageSourceCreateWithData(banner.data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let (red, _, blue) = try Self.color(of: image, x: 234, y: 30)
    #expect(red > 200)
    #expect(blue < 60)
  }

  @Test func animationsKeepMovingWithTheirTiming() throws {
    let banner = try HotlineServerBanners.render(Self.animation(delays: [0.1, 0.2, 0.3]))
    #expect(banner.kind == .gif)
    let source = try #require(CGImageSourceCreateWithData(banner.data as CFData, nil))
    #expect(CGImageSourceGetCount(source) == 3)
    let first = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(first.width == 468 && first.height == 60)
    let delays = (0..<3).map { HotlineServerBanners.delay(of: $0, in: source) }
    #expect(delays.map { ($0 * 100).rounded() } == [10, 20, 30])
  }

  @Test func animationsTooBigToSendBecomeTheirFirstFrame() throws {
    let banner = try HotlineServerBanners.render(Self.animation(delays: [0.1, 0.1]), maximumBytes: 100)
    #expect(banner.kind == .jpeg)
  }

  @Test func whatIsntAPictureIsTurnedDown() {
    #expect(throws: HotlineServerBanners.Failure.self) {
      _ = try HotlineServerBanners.render(Data("not a picture".utf8))
    }
  }

  @Test func bannersAreFetchedFromTheTransferPortOnce() async throws {
    let local = try await LocalServer.start { $0.showsBanner = true }
    defer { Task { await local.stop() } }
    let banner = try HotlineServerBanners.render(Self.picture(width: 600, height: 120, encodedAs: .png))
    await local.server.setBanners([banner], changeEvery: nil)

    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let offered = try #require(try await ada.client.downloadBanner())
    #expect(Int(offered.transferSize) == banner.data.count)

    #expect(try await Self.fetch(offered.referenceNumber, from: local.port + 1, count: banner.data.count) == banner.data)
    // It's gone once it's been fetched.
    #expect(try await Self.fetch(offered.referenceNumber, from: local.port + 1, count: 1).isEmpty)
  }

  @Test func bannersGoNoFasterThanDownloads() async throws {
    let banner = try HotlineServerBanners.render(Self.picture(width: 600, height: 120, encodedAs: .png))
    // Half the banner a second, so it takes about two.
    let rate = max(2_048, banner.data.count / 2)
    let local = try await LocalServer.start {
      $0.showsBanner = true
      $0.files.downloads.bytesPerSecond = rate
    }
    defer { Task { await local.stop() } }
    await local.server.setBanners([banner], changeEvery: nil)
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    let offered = try #require(try await ada.client.downloadBanner())
    let start = ContinuousClock.now
    #expect(try await Self.fetch(offered.referenceNumber, from: local.port + 1, count: banner.data.count) == banner.data)
    #expect(ContinuousClock.now - start >= .seconds(Double(banner.data.count) / Double(rate) * 0.6))
  }

  @Test func withoutABannerTheServerSaysSo() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    await #expect {
      _ = try await ada.client.downloadBanner()
    } throws: { error in
      guard case HotlineClientError.serverError(_, let message) = error else { return false }
      return message == "This server has no banner."
    }
  }

  @Test func theBannerCanBeTurnedOffAndOnWhilePeopleAreOn() async throws {
    let local = try await LocalServer.start()
    defer { Task { await local.stop() } }
    let banner = try HotlineServerBanners.render(Self.picture(width: 600, height: 120, encodedAs: .png))
    await local.server.setBanners([banner], changeEvery: nil)
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }
    // Off, as it starts out, there's none to download.
    await #expect(throws: HotlineClientError.self) {
      _ = try await ada.client.downloadBanner()
    }

    var configuration = local.configuration
    configuration.showsBanner = true
    try await local.server.update(configuration)
    let toldOn = await ada.events.first { if case .serverBanner(let banner) = $0 { banner } else { nil } }
    #expect(toldOn == .download)
    #expect(try await ada.client.downloadBanner() != nil)

    // Turned off, this app's told to look again, and finds there's none.
    ada.events.removeAll()
    configuration.showsBanner = false
    try await local.server.update(configuration)
    let toldOff = await ada.events.first { if case .serverBanner(let banner) = $0 { banner } else { nil } }
    #expect(toldOff == .download)
    await #expect(throws: HotlineClientError.self) {
      _ = try await ada.client.downloadBanner()
    }
  }

  @Test func bannersChangeInOrderOrRandomlyButNeverToTheSameOne() throws {
    #expect(HotlineServer.nextBanner(after: 0, of: 3, order: .inOrder) == 1)
    #expect(HotlineServer.nextBanner(after: 2, of: 3, order: .inOrder) == 0)
    for current in 0..<4 {
      for _ in 0..<50 {
        let next = HotlineServer.nextBanner(after: current, of: 4, order: .random)
        #expect(next != current && (0..<4).contains(next))
      }
    }
    // Of two, it's always the other.
    #expect(HotlineServer.nextBanner(after: 0, of: 2, order: .random) == 1)
    #expect(HotlineServer.nextBanner(after: 1, of: 2, order: .random) == 0)

    // Kept as it's set, and in order when a file from before doesn't say.
    var configuration = HotlineServerConfiguration()
    configuration.bannerOrder = .random
    let read = try JSONDecoder().decode(HotlineServerConfiguration.self, from: JSONEncoder().encode(configuration))
    #expect(read.bannerOrder == .random)
    #expect(try JSONDecoder().decode(HotlineServerConfiguration.self, from: Data("{}".utf8)).bannerOrder == .inOrder)
  }

  @Test func bannersChangeInTurnAndEveryoneIsTold() async throws {
    let local = try await LocalServer.start { $0.showsBanner = true }
    defer { Task { await local.stop() } }
    let first = try HotlineServerBanners.render(Self.picture(width: 600, height: 120, encodedAs: .png))
    let second = try HotlineServerBanners.render(Self.animation(delays: [0.1, 0.1]))
    let ada = try await local.connect(name: "Ada")
    defer { Task { await ada.disconnect() } }

    await local.server.setBanners([first, second], changeEvery: .milliseconds(300))
    let told = await ada.events.first { if case .serverBanner(let banner) = $0 { banner } else { nil } }
    #expect(told == .download)

    // Within a turn or two, the second one's showing.
    let sizes = await eventually { () -> Int? in
      guard let offered = try? await ada.client.downloadBanner(), Int(offered.transferSize) == second.data.count else {
        return nil
      }
      return Int(offered.transferSize)
    }
    #expect(sizes == second.data.count)
  }

  // MARK: -

  /// Connects to the transfer port, asks for a download by its reference, and reads what comes.
  private static func fetch(_ reference: UInt32, from port: UInt16, count: Int) async throws -> Data {
    let socket = try await NetSocket.connect(host: "127.0.0.1", port: port)
    var header = Data("HTXF".utf8)
    header.append(reference, endian: .big)
    header.append(UInt32(0), endian: .big)
    header.append(UInt32(0), endian: .big)
    try await socket.write(header)
    var received = Data()
    while received.count < count {
      guard let chunk = try? await socket.read(upTo: count - received.count) else {
        break
      }
      received.append(chunk)
    }
    await socket.close()
    return received
  }

  /// A picture, blue, with a red band across its middle if asked.
  static func picture(width: Int, height: Int, band: Bool = false, encodedAs type: UTType) throws -> Data {
    let image = try #require(self.image(width: width, height: height, band: band))
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
  }

  /// A GIF with a frame for each delay.
  static func animation(delays: [Double]) throws -> Data {
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, delays.count, nil))
    for (index, delay) in delays.enumerated() {
      let image = try #require(self.image(width: 200 + index, height: 200, band: index % 2 == 0))
      CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
    }
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
  }

  private static func image(width: Int, height: Int, band: Bool) -> CGImage? {
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
      return nil
    }
    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if band {
      context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
      context.fill(CGRect(x: 0, y: height / 2 - height / 40, width: width, height: height / 20))
    }
    return context.makeImage()
  }

  private static func color(of image: CGImage, x: Int, y: Int) throws -> (red: Int, green: Int, blue: Int) {
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = try #require(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
    return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
  }
}
