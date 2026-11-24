#if os(macOS)
import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The server's banners: made from pictures, kept in its folder, and read to be sent.
extension ServerHost {
  /// Makes banners of pictures, keeping the pictures too, in the order they're given, and says
  /// which it couldn't, by name, for whoever chose them to be told at once. The work's done on
  /// the server's threads. The first turns the banner on, as there was none to show.
  @discardableResult
  func addBanners(from urls: [URL]) async -> [String] {
    let folder = self.folder.bannersURL
    var unusable: [String] = []
    for url in urls {
      let id = UUID()
      do {
        let entry = try await HotlineServerWork.run {
          let accessing = url.startAccessingSecurityScopedResource()
          defer {
            if accessing {
              url.stopAccessingSecurityScopedResource()
            }
          }
          let original = try Data(contentsOf: url)
          let banner: HotlineServerBannerImage
          do {
            banner = try HotlineServerBanners.render(original, id: id)
          } catch where Self.isSVG(url, original) {
            // ImageIO can't read SVG, but AppKit can draw it as a picture first.
            banner = try HotlineServerBanners.render(try Self.rasterizedSVG(original), id: id)
          }
          let entry = HotlineServerConfiguration.Banner(id: id, kind: banner.kind, name: url.lastPathComponent)
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          try original.write(to: folder.appending(component: "\(id.uuidString) Original.\(url.pathExtension.isEmpty ? "picture" : url.pathExtension)"))
          try banner.data.write(to: Self.bannerURL(entry, in: folder))
          return entry
        }
        self.update { $0.banners.append(entry) }
      } catch {
        unusable.append(url.lastPathComponent)
      }
    }
    return unusable
  }

  /// Whether a picture's an SVG, by its extension, or for one without, by how it starts.
  nonisolated static func isSVG(_ url: URL, _ data: Data) -> Bool {
    if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .svg) {
      return true
    }
    return String(decoding: data.prefix(1024), as: UTF8.self).contains("<svg")
  }

  /// An SVG drawn as a PNG, big enough to fill a banner at twice its size once it's cropped, as
  /// pictures for banners are. One with no size of its own is drawn at that size. One very long
  /// and thin is kept to 8192 pixels on its longest side.
  nonisolated static func rasterizedSVG(_ data: Data) throws -> Data {
    guard let image = NSImage(data: data) else {
      throw HotlineServerBanners.Failure.unreadable
    }
    let banner = CGSize(width: 936, height: 120)
    let size = image.size.width > 0 && image.size.height > 0 ? image.size : banner
    let scale = min(max(banner.width / size.width, banner.height / size.height), 8192 / max(size.width, size.height))
    let width = max(1, Int((size.width * scale).rounded()))
    let height = max(1, Int((size.height * scale).rounded()))
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
      throw HotlineServerBanners.Failure.unreadable
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.restoreGraphicsState()
    let png = NSMutableData()
    guard let picture = context.makeImage(),
          let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
      throw HotlineServerBanners.Failure.unreadable
    }
    CGImageDestinationAddImage(destination, picture, nil)
    guard CGImageDestinationFinalize(destination) else {
      throw HotlineServerBanners.Failure.unreadable
    }
    return png as Data
  }

  /// Removes a banner, and its picture. Removing the last turns the banner off.
  func removeBanner(_ banner: HotlineServerConfiguration.Banner) {
    let files = (try? FileManager.default.contentsOfDirectory(at: self.folder.bannersURL, includingPropertiesForKeys: nil)) ?? []
    for file in files where file.lastPathComponent.hasPrefix(banner.id.uuidString) {
      try? FileManager.default.removeItem(at: file)
    }
    self.update { $0.banners.removeAll { $0.id == banner.id } }
  }

  func moveBanners(from offsets: IndexSet, to destination: Int) {
    self.update { $0.banners.move(fromOffsets: offsets, toOffset: destination) }
  }

  /// Where a banner's kept, as it's sent.
  func bannerURL(_ banner: HotlineServerConfiguration.Banner) -> URL {
    Self.bannerURL(banner, in: self.folder.bannersURL)
  }

  nonisolated static func bannerURL(_ banner: HotlineServerConfiguration.Banner, in folder: URL) -> URL {
    folder.appending(component: "\(banner.id.uuidString).\(banner.kind == .gif ? "gif" : "jpg")")
  }

  /// The banners, read on the server's threads: only those that are what a banner's made as, a
  /// JPEG or a GIF no bigger than a banner can be, as one could have come from anywhere in an
  /// imported server.
  func bannerImages() async -> [HotlineServerBannerImage] {
    let banners = self.configuration.banners
    let folder = self.folder.bannersURL
    return (try? await HotlineServerWork.run {
      banners.compactMap { banner in
        let url = Self.bannerURL(banner, in: folder)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= HotlineServerBanners.maximumBytes,
              let data = try? Data(contentsOf: url),
              data.starts(with: banner.kind == .gif ? Array("GIF8".utf8) : [0xFF, 0xD8, 0xFF]) else {
          return nil
        }
        return HotlineServerBannerImage(id: banner.id, data: data, kind: banner.kind)
      }
    }) ?? []
  }
}
#endif
