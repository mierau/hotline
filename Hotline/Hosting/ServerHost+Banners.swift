#if os(macOS)
import Foundation

/// The server's banners: made from pictures, kept in its folder, and read to be sent.
extension ServerHost {
  /// Makes banners of pictures, keeping the pictures too, in the order they're given. The work's
  /// done on the server's threads. The first turns the banner on, as there was none to show.
  func addBanners(from urls: [URL]) async {
    let folder = self.folder.bannersURL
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
          let banner = try HotlineServerBanners.render(original, id: id)
          let entry = HotlineServerConfiguration.Banner(id: id, kind: banner.kind, name: url.lastPathComponent)
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          try original.write(to: folder.appending(component: "\(id.uuidString) Original.\(url.pathExtension.isEmpty ? "picture" : url.pathExtension)"))
          try banner.data.write(to: Self.bannerURL(entry, in: folder))
          return entry
        }
        self.update { $0.banners.append(entry) }
      } catch {
        self.problem = "\(url.lastPathComponent) isn't a picture Hotline can make a banner of."
      }
    }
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
