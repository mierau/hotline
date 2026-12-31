import Foundation

/// File Search draft: https://github.com/fogWraith/Hotline/pull/11
enum HotlineFileSearch {
  static let capability: UInt32 = 1 << 21
  static let serverLink: UInt64 = 1 << 11

  static func negotiated(_ login: HotlineTransaction) -> Bool {
    guard login.completeFields, let field = login.getField(type: .capabilities) else { return false }
    let bits = field.data.suffix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    return bits & (UInt64(capability) | serverLink) == UInt64(capability)
  }

  /// Search uses the listing's encoding. ASCII alone can't distinguish UTF-8 from Mac Roman.
  static func listingEncoding(_ entries: [HotlineTransactionField]) -> String.Encoding? {
    var encoding: String.Encoding?
    for entry in entries {
      guard let length = entry.data.read(UInt16.self, at: 18), entry.data.count == 20 + Int(length),
            let evidence = HotlineTextEncoding.evidence(in: Array(entry.data.dropFirst(20))) else { continue }
      if evidence != .utf8 { return .macOSRoman }
      encoding = .utf8
    }
    return encoding
  }

  enum Failure: UInt16, LocalizedError {
    case failed = 1
    case invalid = 2
    case unavailable = 3
    case busy = 4
    case declined = 5

    var errorDescription: String? {
      switch self {
      case .failed: "The server couldn't complete the search."
      case .invalid: "Use a nonblank name of 1–255 bytes in the server’s encoding."
      case .unavailable: "That folder is unavailable."
      case .busy: "The server is busy. Try again in a moment."
      case .declined: "The server declined this search."
      }
    }
  }

  static func validQuery(_ query: String) -> Bool {
    !query.utf8.contains(0) && query.unicodeScalars.contains { !$0.properties.isWhitespace }
  }

  static func request(id: UInt32, query: String, path: [String], encoding: String.Encoding) throws -> HotlineTransaction {
    guard id != 0, validQuery(query), let data = query.data(using: encoding),
          (1...255).contains(data.count) else { throw Failure.invalid }
    var request = HotlineTransaction(id: id, type: .searchFiles)
    request.setFieldData(type: .fileName, val: data)
    if !path.isEmpty {
      try request.setFieldPath(type: .filePath, val: path, fileEncoding: encoding)
    }
    return request
  }

  /// Refuse a conversion that would send different bytes on Get Info or Download.
  /// A slash is part of a name, never a separator in a Hotline path.
  private static func validName(_ name: String, bytes: ArraySlice<UInt8>, encoding: String.Encoding) -> Bool {
    (1...255).contains(bytes.count) && !bytes.contains(0) && name.data(using: encoding)?.elementsEqual(bytes) == true
  }

  static func path(_ bytes: [UInt8], encoding: String.Encoding) throws -> [String] {
    guard let count = bytes.read(UInt16.self, at: 0) else { throw HotlineClientError.invalidResponse }
    var offset = 2
    var path: [String] = []
    for _ in 0..<count {
      guard offset + 3 <= bytes.count else { throw HotlineClientError.invalidResponse }
      let length = Int(bytes[offset + 2])
      offset += 3
      guard offset + length <= bytes.count else { throw HotlineClientError.invalidResponse }
      let part = bytes[offset..<(offset + length)]
      guard let name = String(bytes: part, encoding: encoding),
            validName(name, bytes: part, encoding: encoding) else { throw HotlineClientError.invalidResponse }
      path.append(name)
      offset += length
    }
    guard offset == bytes.count else { throw HotlineClientError.invalidResponse }
    return path
  }

  static func results(_ reply: HotlineTransaction, scope: [String], encoding: String.Encoding) throws -> (files: [HotlineFile], incomplete: Bool) {
    let options = reply.getFieldList(type: .options)
    guard reply.isReply == 1, reply.type == .reply, reply.completeFields,
          reply.dataSize == reply.totalSize, reply.dataSize > 0 else { throw HotlineClientError.invalidResponse }
    let reasons = reply.getFieldList(type: .fileSearchError)
    if reply.errorCode != 0 {
      guard options.isEmpty, reply.getFieldList(type: .fileSearchResult).isEmpty,
            reply.getFieldList(type: .errorText).count == 1 else { throw HotlineClientError.invalidResponse }
      guard let reason = reasons.first else { throw Failure.failed }
      guard reasons.count == 1, reason.data.count == 2, let code = reason.getUInt16() else {
        throw HotlineClientError.invalidResponse
      }
      throw Failure(rawValue: code) ?? .failed
    }
    guard reasons.isEmpty, options.count == 1, [2, 4].contains(options[0].data.count),
          let flags = options[0].data.last else { throw HotlineClientError.invalidResponse }

    let files = try reply.getFieldList(type: .fileSearchResult).map { result in
      let nested = HotlineTransaction.fieldList(in: result.data)
      let paths = nested.fields.filter { $0.type == .filePath }
      let entries = nested.fields.filter { $0.type == .fileNameWithInfo }
      // This client does not offer Large Files, so 497 is never legal here.
      guard nested.complete, paths.count == 1, entries.count == 1,
            !nested.fields.contains(where: { $0.type == .fileSize64 }) else {
        throw HotlineClientError.invalidResponse
      }
      let parent = try path(paths[0].data, encoding: encoding)
      let entry = entries[0].data
      guard parent.starts(with: scope), let length = entry.read(UInt16.self, at: 18),
            entry.count == 20 + Int(length), entry[12..<16].allSatisfy({ $0 == 0 }),
            let file = entries[0].getFile(encoding: encoding),
            validName(file.name, bytes: entry.dropFirst(20), encoding: encoding) else {
        throw HotlineClientError.invalidResponse
      }
      file.path = parent + [file.name]
      return file
    }
    return (files, flags & 1 != 0)
  }
}

extension HotlineTransaction {
  mutating func setFileName(_ name: String, type: HotlineTransactionFieldType = .fileName, encoding: String.Encoding?) throws {
    guard let encoding else {
      self.setFieldString(type: type, val: name)
      return
    }
    guard let data = name.data(using: encoding), (1...255).contains(data.count), !data.contains(0) else {
      throw HotlineClientError.tooLong
    }
    self.setFieldData(type: type, val: data)
  }
}
