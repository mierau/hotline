import SwiftUI

@Observable final class Tracker {
  let address: String
  let port: Int
  
  init(address: String, port: Int = HotlinePorts.DefaultTrackerPort) {
    self.address = address
    self.port = port
  }
  
  /// Trackers many servers are listed on, which answered when they were looked up on Nov 30, 2026,
  /// with the one the Servers window shows first, first, to add from a menu: in the Servers window,
  /// to browse, and in a hosted server's settings, to be listed on.
  static let popular = [
    "hltracker.com",
    "hotline.duckdns.org",
    "tracked.nailbat.com",
    "tracker.preterhuman.net",
    "hotline.boffomac.com",
    "saddle.dyndns.org",
    "hotline.ubersoft.org",
  ]

  static func parseTrackerAddressAndPort(_ address: String) -> (String, Int) {
    let url = URL(string: "hotlinetracker://\(address)")
    let port = url?.port ?? HotlinePorts.DefaultTrackerPort
    let host = url?.host(percentEncoded: false) ?? ""
    return (host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), port)
  }
}
