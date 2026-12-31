import Foundation
import NetSocket
import Testing
@testable import Hotline

@Suite(.serialized, .timeLimit(.minutes(1)))
struct FileSearchTests {
  private func bytes(_ hex: String) -> [UInt8] {
    stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! }
  }

  private func reply(_ hex: String) throws -> HotlineTransaction {
    let data = bytes(hex)
    var reply = try #require(HotlineTransaction(from: data))
    reply.decodeFields(from: Array(data.dropFirst(20)))
    return reply
  }

  private let example = "000100000000002a000000000000003d0000003d000200710002000004300031000200ca00090001000004446f637300c8001e54455854747478740000007b000000000000000a526561644d652e747874"

  @Test func login() {
    var login = HotlineTransaction(id: 1, type: .login)
    #expect(!HotlineFileSearch.negotiated(login))
    login.setFieldUInt32(type: .capabilities, val: HotlineFileSearch.capability)
    #expect(login.encoded().suffix(8).elementsEqual(bytes("01f0000400200000")))
    for mask in ["200000", "00200002", "a00000000000200000"] {
      login.fields = [RawClient.field(.capabilities, bytes(mask))]
      #expect(HotlineFileSearch.negotiated(login))
    }
    login.fields = [RawClient.field(.capabilities, bytes("00200800"))]
    #expect(!HotlineFileSearch.negotiated(login))
  }

  @Test func olderServerKeepsOrdinaryFileListings() async throws {
    let local = try await LocalServer.start()
    defer { await local.stop() }
    let guest = try await local.connect()
    defer { await guest.disconnect() }
    #expect(await guest.client.server?.supportsFileSearch == false)
    await #expect(throws: HotlineFileSearch.Failure.declined) { try await guest.client.searchFiles(query: "test") }
    #expect(try await guest.client.getFileList().isEmpty)
  }

  @Test func wireExamples() throws {
    let request = try HotlineFileSearch.request(id: 42, query: "readme", path: [], encoding: .macOSRoman)
    #expect(request.encoded() == bytes("000004060000002a000000000000000c0000000c000100c90006726561646d65"))
    let result = try HotlineFileSearch.results(reply(example), scope: [], encoding: .macOSRoman)
    #expect(!result.incomplete)
    #expect(result.files.map(\.path) == [["Docs", "ReadMe.txt"]])
    #expect(result.files.first?.fileSize == 123)
    let partial = try reply("000100000000002a0000000000000008000000080001007100020001")
    let empty = try HotlineFileSearch.results(partial, scope: [], encoding: .macOSRoman)
    #expect(empty.incomplete && empty.files.isEmpty)
    var future = partial
    future.fields = [RawClient.field(.options, [0x80, 0, 0, 0])]
    #expect(try !HotlineFileSearch.results(future, scope: [], encoding: .utf8).incomplete)
  }

  private let busy = "000100000000002a00000001000000100000001000020064000442757379043100020004"

  @Test func failureReasons() throws {
    var failure = try reply(busy)
    #expect(throws: HotlineFileSearch.Failure.busy) { try HotlineFileSearch.results(failure, scope: [], encoding: .utf8) }
    failure.errorCode = 4
    failure.fields.removeLast()
    for code in [nil, 0, 2, 3, 4, 5, 99] as [UInt16?] {
      var answer = failure
      if let code { answer.setFieldUInt16(type: .fileSearchError, val: code) }
      let expected = code.flatMap(HotlineFileSearch.Failure.init(rawValue:)) ?? .failed
      #expect(throws: expected) { try HotlineFileSearch.results(answer, scope: [], encoding: .utf8) }
    }
    failure.setFieldUInt32(type: .fileSearchError, val: 4)
    #expect(throws: HotlineClientError.self) { try HotlineFileSearch.results(failure, scope: [], encoding: .utf8) }
  }

  @Test func folderCreatorIsIgnored() throws {
    let folder = try reply(example.replacingOccurrences(of: "5445585474747874", with: "666c64724d414353"))
    let result = try HotlineFileSearch.results(folder, scope: [], encoding: .macOSRoman)
    #expect(result.files.first?.isFolder == true)
  }

  @Test func searchWithOrdinaryLogin() async throws {
    let result = try reply(example)
    let busyReply = try reply(busy)
    let peer = try await TransferServer<Void>.start { socket in
      _ = try await socket.read(12)
      try await socket.write(Data("TRTP\0\0\0\0".utf8))
      let login = try await socket.receive(HotlineTransaction.self, endian: .big)
      try #require(login.type == .login)
      #expect(login.getField(type: .versionNumber)?.getUInt32() == 123)
      #expect(login.getField(type: .userName)?.getString() == "Tester")
      #expect(login.getField(type: .userIconID)?.getUInt16() == 128)
      #expect(HotlineFileSearch.negotiated(login))
      var response = HotlineTransaction(id: login.id, type: .reply)
      response.isReply = 1
      response.setFieldUInt32(type: .capabilities, val: HotlineFileSearch.capability)
      try await socket.send(response, endian: .big)

      let search = try await socket.receive(HotlineTransaction.self, endian: .big)
      try #require(search.type == .searchFiles)
      #expect(search.getField(type: .fileName)?.getString() == "readme")
      var answer = result
      answer.id = search.id
      try await socket.send(answer, endian: .big)

      // The same error packet must only mean Busy for the search request.
      let a = try await socket.receive(HotlineTransaction.self, endian: .big)
      let b = try await socket.receive(HotlineTransaction.self, endian: .big)
      for request in [a, b] {
        var failure = busyReply
        failure.id = request.id
        try await socket.send(failure, endian: .big)
      }
    }
    let client = try await HotlineClient.connect(host: "127.0.0.1", port: peer.listener.port,
      login: HotlineLogin(login: "", password: "", username: "Tester", iconID: 128))
    defer { await client.disconnect() }
    let answer = try await client.searchFiles(query: "readme")
    #expect(answer.files.map(\.path) == [["Docs", "ReadMe.txt"]])
    let search = Task { try await client.searchFiles(query: "other") }
    await ServerFilesTests.expect("Busy") { _ = try await client.getFileList() }
    await #expect(throws: HotlineFileSearch.Failure.busy) { try await search.value }
    try await peer.result()
  }

  @Test func malformedResultsRejectTheWholeReply() throws {
    let good = try reply(example)
    var short = good
    short.totalSize += 1
    #expect(throws: HotlineClientError.self) { try HotlineFileSearch.results(short, scope: [], encoding: .utf8) }
    let result = good.fields[1].data
    for bad in [[], Array(result.dropLast()), result + [0], Array(result.dropLast()) + [0],
                [0, 3] + result.dropFirst(2) + bytes("00ca00020000"),
                [0, 3] + result.dropFirst(2) + bytes("01f10008000000000000007b")] {
      var broken = good
      broken.fields.append(RawClient.field(.fileSearchResult, Array(bad)))
      #expect(throws: HotlineClientError.self) { try HotlineFileSearch.results(broken, scope: [], encoding: .utf8) }
    }
    for fields in [Array(good.fields.dropFirst()), good.fields + [good.fields[0]], [RawClient.field(.options, [0])]] {
      var broken = good
      broken.fields = fields
      #expect(throws: HotlineClientError.self) { try HotlineFileSearch.results(broken, scope: [], encoding: .utf8) }
    }
    #expect(throws: HotlineClientError.self) { try HotlineFileSearch.results(good, scope: ["Other"], encoding: .utf8) }
    #expect(!HotlineTransaction.fieldList(in: bytes("000100710002000000")).complete)
    #expect(HotlineTransaction.fieldList(in: bytes("0001ffff00020000")).complete)
  }

  @Test func listingEncoding() {
    func entry(_ name: [UInt8]) -> HotlineTransactionField {
      RawClient.field(.fileNameWithInfo, [UInt8](repeating: 0, count: 19) + [UInt8(name.count)] + name)
    }
    let ascii = entry(Array("Docs".utf8))
    let utf8 = entry(Array("café".utf8))
    let roman = entry([0x8e])
    #expect(HotlineFileSearch.listingEncoding([ascii]) == nil)
    #expect(HotlineFileSearch.listingEncoding([ascii, utf8]) == .utf8)
    #expect(HotlineFileSearch.listingEncoding([utf8, roman]) == .macOSRoman)
  }

  @Test func literalQueriesAndEncoding() throws {
    for query in ["", "\u{a0}\t", "a\0b", String(repeating: "é", count: 128)] {
      #expect(throws: HotlineFileSearch.Failure.invalid) {
        try HotlineFileSearch.request(id: 1, query: query, path: [], encoding: .utf8)
      }
    }
    let request = try HotlineFileSearch.request(id: 1, query: " é ", path: ["a/b"], encoding: .macOSRoman)
    #expect(request.fields[0].data == [32, 0x8e, 32])
    #expect(request.fields[1].data == bytes("0001000003612f62"))
  }
}
