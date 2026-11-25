#if os(macOS)
import CommonCrypto
import CryptoKit
import Foundation
import NetSocket
import Security

/// A whole server in one file, for moving it to another Mac: its settings, a copy of its database,
/// its banners and its key, locked with a password, as the key's in it. Its shared files aren't,
/// as they can be huge.
///
/// The file is "HLSV", a version, the salt and rounds the password's key was made with, and then
/// everything sealed with AES-GCM: a count of files, then for each its path, length and bytes.
public enum HotlineServerArchive {
  public enum Failure: Error, Equatable {
    /// It isn't an exported server.
    case notAnArchive
    /// The password isn't the one it was locked with.
    case wrongPassword
    /// It has something in it a server's folder never does, which it won't write.
    case unexpectedFile(String)
    /// It's bigger than a server could be.
    case tooLarge
  }

  /// The biggest an archive can be, and what's in it.
  static let maximumSize = 2 * 1024 * 1024 * 1024
  static let maximumFiles = 1_000

  /// The biggest a file in an archive can be, by where it goes.
  static func maximumSize(of path: String) -> Int {
    switch path {
    case "Server.sqlite":
      return 1024 * 1024 * 1024
    case "Server.json":
      return 1024 * 1024
    default:
      return path.hasPrefix("Banners/") ? 64 * 1024 * 1024 : 1024 * 1024
    }
  }

  static let magic = Data("HLSV".utf8)
  static let version: UInt16 = 1
  static let rounds: UInt32 = 200_000
  /// The rounds an archive can say its key was made with: no fewer than any ever made has, and not
  /// so many that opening one takes more than seconds.
  static let roundsAllowed: ClosedRange<UInt32> = 100_000...10_000_000

  /// Writes everything in `folder` to `url`, with a consistent copy of `database`, which can be
  /// in use. The work's done on the server's threads.
  public static func export(_ folder: HotlineServerFolder, database: HotlineServerDatabase, to url: URL, password: String) async throws {
    let scratch = FileManager.default.temporaryDirectory.appending(component: "Hotline Server Export \(UUID().uuidString)")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let databaseCopy = scratch.appending(component: "Server.sqlite")
    try await database.copy(to: databaseCopy)

    try await HotlineServerWork.run {
      var files: [(String, Data)] = [("Server.sqlite", try Data(contentsOf: databaseCopy))]
      if let settings = try? Data(contentsOf: folder.configurationURL) {
        files.append(("Server.json", settings))
      }
      for (directory, name) in [(folder.bannersURL, "Banners"), (folder.identityURL, "Identity")] {
        let contents = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        for file in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
          if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            files.append(("\(name)/\(file.lastPathComponent)", try Data(contentsOf: file)))
          }
        }
      }
      try Self.seal(files, password: password).write(to: url, options: .atomic)
    }
  }

  /// Puts the server in `url` in `folder`, keeping what was there beside it, renamed, in case it's
  /// wanted. The server mustn't be running. The work's done on the server's threads.
  ///
  /// Nothing in the archive is trusted, as it could have come from anyone: its database is made
  /// anew, of only what a server keeps, as a server would have kept it, rather than used as it is.
  public static func `import`(from url: URL, password: String, into folder: HotlineServerFolder) async throws {
    // Written whole somewhere new first, so a problem leaves what's there as it was.
    let parent = folder.url.deletingLastPathComponent()
    let incoming = parent.appending(component: "\(folder.url.lastPathComponent) (Importing)")
    let importedDatabase = FileManager.default.temporaryDirectory.appending(component: "Hotline Server Import \(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: importedDatabase) }
    do {
      let hasDatabase = try await HotlineServerWork.run {
        let files = try Self.open(Self.read(url), password: password)
        try? FileManager.default.removeItem(at: incoming)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        var hasDatabase = false
        for (path, data) in files {
          if path == "Server.sqlite" {
            try FileManager.default.createDirectory(at: importedDatabase, withIntermediateDirectories: true)
            try data.write(to: importedDatabase.appending(component: path))
            hasDatabase = true
            continue
          }
          let destination = incoming.appending(path: path)
          try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
          try data.write(to: destination)
        }
        return hasDatabase
      }
      if hasDatabase {
        let contents = try await HotlineServerWork.run {
          try HotlineServerDatabase.readUntrusted(importedDatabase.appending(component: "Server.sqlite"))
        }
        let database = try await HotlineServerWork.run {
          try HotlineServerDatabase(url: incoming.appending(component: "Server.sqlite"))
        }
        try await database.insert(contents)
        await database.close()
      }
      try await HotlineServerWork.run {
        if FileManager.default.fileExists(atPath: folder.url.path(percentEncoded: false)) {
          let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: ".")
          try FileManager.default.moveItem(at: folder.url, to: parent.appending(component: "\(folder.url.lastPathComponent) (Before Import \(stamp))"))
        }
        try FileManager.default.moveItem(at: incoming, to: folder.url)
      }
    } catch {
      try? FileManager.default.removeItem(at: incoming)
      throw error
    }
  }

  /// An archive's bytes, unless it's bigger than any server's could be.
  private static func read(_ url: URL) throws -> Data {
    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard size <= self.maximumSize else {
      throw Failure.tooLarge
    }
    return try Data(contentsOf: url, options: .mappedIfSafe)
  }

  // MARK: -

  static func seal(_ files: [(String, Data)], password: String) throws -> Data {
    var contents = Data()
    contents.append(UInt32(files.count), endian: .big)
    for (path, data) in files {
      let pathBytes = Data(path.utf8)
      contents.append(UInt16(pathBytes.count), endian: .big)
      contents.append(pathBytes)
      contents.append(UInt64(data.count), endian: .big)
      contents.append(data)
    }

    var random = SystemRandomNumberGenerator()
    let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &random) })
    let sealed = try AES.GCM.seal(contents, using: try self.key(password, salt: salt, rounds: self.rounds))
    guard let combined = sealed.combined else {
      throw Failure.notAnArchive
    }

    var archive = self.magic
    archive.append(self.version, endian: .big)
    archive.append(salt)
    archive.append(self.rounds, endian: .big)
    archive.append(combined)
    return archive
  }

  static func open(_ archive: Data, password: String) throws -> [(String, Data)] {
    guard archive.count > 26, archive.prefix(4) == self.magic,
          archive.read(UInt16.self, at: 4, endian: .big) == self.version,
          let rounds = archive.read(UInt32.self, at: 22, endian: .big), self.roundsAllowed.contains(rounds) else {
      throw Failure.notAnArchive
    }
    let salt = archive.subdata(in: (archive.startIndex + 6)..<(archive.startIndex + 22))
    let contents: Data
    do {
      contents = try AES.GCM.open(AES.GCM.SealedBox(combined: archive.dropFirst(26)), using: try self.key(password, salt: salt, rounds: rounds))
    } catch {
      throw Failure.wrongPassword
    }

    var files: [(String, Data)] = []
    var offset = 0
    guard let count = contents.read(UInt32.self, at: offset, endian: .big) else {
      throw Failure.notAnArchive
    }
    offset += 4
    guard count <= self.maximumFiles else {
      throw Failure.tooLarge
    }
    for _ in 0..<count {
      guard let pathLength = contents.read(UInt16.self, at: offset, endian: .big),
            let path = contents.read(Int(pathLength), at: offset + 2).flatMap({ String(data: $0, encoding: .utf8) }),
            let size = contents.read(UInt64.self, at: offset + 2 + Int(pathLength), endian: .big),
            let length = Int(exactly: size), length <= contents.count,
            let data = contents.read(length, at: offset + 2 + Int(pathLength) + 8) else {
        throw Failure.notAnArchive
      }
      guard self.isServerFile(path) else {
        throw Failure.unexpectedFile(path)
      }
      guard data.count <= self.maximumSize(of: path) else {
        throw Failure.tooLarge
      }
      files.append((path, data))
      offset += 2 + Int(pathLength) + 8 + length
    }
    return files
  }

  /// Whether a path is one a server's folder has: its settings, its database, or a file directly in
  /// Banners or Identity, never anywhere else.
  static func isServerFile(_ path: String) -> Bool {
    if path == "Server.json" || path == "Server.sqlite" {
      return true
    }
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, ["Banners", "Identity"].contains(parts[0]) else {
      return false
    }
    let name = parts[1]
    return !name.isEmpty && name != "." && name != ".." && !name.contains("\\") && !name.contains("\0")
  }

  private static func key(_ password: String, salt: Data, rounds: UInt32) throws -> SymmetricKey {
    let passwordBytes = Array(password.utf8)
    var derived = [UInt8](repeating: 0, count: 32)
    let status = salt.withUnsafeBytes { saltBytes in
      CCKeyDerivationPBKDF(
        CCPBKDFAlgorithm(kCCPBKDF2),
        passwordBytes.map { CChar(bitPattern: $0) }, passwordBytes.count,
        saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
        &derived, derived.count
      )
    }
    // Never a key of nothing, which would lock a copy with no lock at all.
    guard status == kCCSuccess else {
      throw CocoaError(.featureUnsupported)
    }
    return SymmetricKey(data: derived)
  }
}
#endif
