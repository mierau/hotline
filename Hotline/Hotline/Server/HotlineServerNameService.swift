#if os(macOS)
import Foundation

/// Keeps a server's name pointed at its address on the internet, with the service that gave the
/// name. Its address changes now and then, as most homes' do, and the name follows it, so people
/// can always connect by the name, and Hotline keeps trusting the server under it.
public enum HotlineServerNameService {
  public enum Failure: Error, Equatable {
    /// The service said no: the name isn't one of the token's, or the token isn't right.
    case refused
    /// The service couldn't be reached, or answered with something else, saying what.
    case unreachable(String)
  }

  /// Points `name` at `address`, with the token the service gave for it, or at whatever address
  /// the request comes from, for nil. Throws `refused` when the service won't.
  public static func update(_ name: HotlineServerConfiguration.Name, token: String, address: String?, session: URLSession = Self.session) async throws {
    guard let url = Self.updateURL(for: name, token: token, address: address) else {
      throw Failure.refused
    }
    let body: String
    do {
      let (data, response) = try await session.data(from: url)
      guard (response as? HTTPURLResponse)?.statusCode == 200 else {
        throw Failure.unreachable("It answered with \((response as? HTTPURLResponse)?.statusCode ?? 0).")
      }
      body = String(decoding: data.prefix(256), as: UTF8.self)
    } catch let failure as Failure {
      throw failure
    } catch {
      throw Failure.unreachable(error.localizedDescription)
    }
    try Self.check(body, from: name.service)
  }

  /// Where a name's address is set, with its token, and the address when it's given, which is
  /// sent rather than taken from wherever the request comes from, as that could be a relay.
  static func updateURL(for name: HotlineServerConfiguration.Name, token: String, address: String?) -> URL? {
    switch name.service {
    case .duckDNS:
      var components = URLComponents(string: "https://www.duckdns.org/update")
      var items = [URLQueryItem(name: "domains", value: name.label), URLQueryItem(name: "token", value: token)]
      if let address {
        items.append(URLQueryItem(name: "ip", value: address))
      }
      components?.queryItems = items
      return components?.url
    }
  }

  /// What the service's answer says: done, or refused.
  static func check(_ body: String, from service: HotlineServerConfiguration.Name.Service) throws {
    switch service {
    case .duckDNS:
      // "OK", or "KO" for a name or token that isn't right.
      let answer = body.trimmingCharacters(in: .whitespacesAndNewlines)
      if answer == "OK" {
        return
      }
      if answer == "KO" {
        throw Failure.refused
      }
      throw Failure.unreachable("It answered with something other than OK.")
    }
  }

  /// Whether `typed` could be a token: DuckDNS's are UUIDs, but any short run of letters, digits
  /// and hyphens is taken, as the service is what knows.
  public static func token(_ typed: String) -> String? {
    let token = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (8...128).contains(token.count), token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
      return nil
    }
    return token
  }

  // MARK: - Where a Domain Points

  /// What a domain's records say, as this Mac finds them.
  public enum Lookup: Sendable, Equatable {
    /// Its IPv4 addresses, with any CNAME record followed to them.
    case found([String])
    /// It has none: no record yet, or none for IPv4.
    case notFound
    /// It couldn't be looked up, as while this Mac's offline.
    case failed
  }

  /// Looks up where `host` points, as this Mac looks up any name, with whatever it's kept of
  /// earlier answers, for as long as they last.
  public static func lookUp(_ host: String) async -> Lookup {
    await withCheckedContinuation { continuation in
      // Away from everything else, as it can wait a while for an answer.
      DispatchQueue.global(qos: .utility).async {
        continuation.resume(returning: Self.lookUpNow(host))
      }
    }
  }

  private static func lookUpNow(_ host: String) -> Lookup {
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var results: UnsafeMutablePointer<addrinfo>?
    let error = getaddrinfo(host, nil, &hints, &results)
    defer {
      if let results {
        freeaddrinfo(results)
      }
    }
    guard error == 0 else {
      return error == EAI_NONAME || error == EAI_NODATA ? .notFound : .failed
    }
    var addresses: [String] = []
    var next = results
    while let info = next {
      defer { next = info.pointee.ai_next }
      guard let address = info.pointee.ai_addr, address.pointee.sa_family == UInt8(AF_INET) else {
        continue
      }
      var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(address, info.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else {
        continue
      }
      let found = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
      if !addresses.contains(found) {
        addresses.append(found)
      }
    }
    return addresses.isEmpty ? .notFound : .found(addresses)
  }

  /// A session for the service: nothing kept, no cookies, and not long to wait.
  public static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 20
    configuration.timeoutIntervalForResource = 30
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    return URLSession(configuration: configuration)
  }()
}

extension HotlineServerFolder {
  /// Where the token for the service that keeps the server's name pointed at it is kept: with its
  /// key, as it moves with it, and as private.
  public var nameTokenURL: URL {
    self.identityURL.appending(component: "Name Token")
  }

  /// The token kept for the server's name, if there is one.
  public func loadNameToken() -> String? {
    (try? String(contentsOf: self.nameTokenURL, encoding: .utf8)).flatMap(HotlineServerNameService.token)
  }

  /// Keeps a token for the server's name, readable only by this Mac's user, or forgets it for nil.
  public func saveNameToken(_ token: String?) throws {
    guard let token else {
      try? FileManager.default.removeItem(at: self.nameTokenURL)
      return
    }
    try FileManager.default.createDirectory(at: self.identityURL, withIntermediateDirectories: true)
    try Data(token.utf8).write(to: self.nameTokenURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.nameTokenURL.path(percentEncoded: false))
  }
}
#endif
