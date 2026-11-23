#if os(macOS)
import Foundation

/// The folder a server keeps everything in, so it can be backed up or moved as one:
///
/// - `Server.json`: its configuration
/// - `Server.sqlite`: accounts, bans and activity
/// - `Banners/`: its banners, as given and as sent
/// - `Identity/`: the key and certificate it takes encrypted connections with
public struct HotlineServerFolder: Sendable {
  public let url: URL

  public init(url: URL) {
    self.url = url
  }

  public var configurationURL: URL { self.url.appending(component: "Server.json") }
  public var databaseURL: URL { self.url.appending(component: "Server.sqlite") }
  public var bannersURL: URL { self.url.appending(component: "Banners", directoryHint: .isDirectory) }
  public var identityURL: URL { self.url.appending(component: "Identity", directoryHint: .isDirectory) }

  /// The configuration saved here, or the default one when nothing's been saved.
  public func loadConfiguration() throws -> HotlineServerConfiguration {
    guard FileManager.default.fileExists(atPath: self.configurationURL.path(percentEncoded: false)) else {
      return HotlineServerConfiguration()
    }
    let data = try Data(contentsOf: self.configurationURL)
    return try JSONDecoder().decode(Stored.self, from: data).configuration
  }

  /// Saves the configuration, replacing what was there all at once.
  public func save(_ configuration: HotlineServerConfiguration) throws {
    try FileManager.default.createDirectory(at: self.url, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(Stored(configuration: configuration))
    try data.write(to: self.configurationURL, options: .atomic)
  }

  /// Opens the database here, making it if needed.
  public func openDatabase() throws -> HotlineServerDatabase {
    try FileManager.default.createDirectory(at: self.url, withIntermediateDirectories: true)
    return try HotlineServerDatabase(url: self.databaseURL)
  }

  /// The configuration with the version of the file it's in, so a later version can tell what
  /// it's reading.
  private struct Stored: Codable {
    var version = 1
    var configuration: HotlineServerConfiguration

    init(configuration: HotlineServerConfiguration) {
      self.configuration = configuration
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
      self.configuration = try container.decodeIfPresent(HotlineServerConfiguration.self, forKey: .configuration) ?? HotlineServerConfiguration()
    }
  }
}
#endif
