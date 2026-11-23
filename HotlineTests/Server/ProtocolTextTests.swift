import Foundation
import Testing
@testable import Hotline

/// Text as the server writes it: UTF-8 for clients that write UTF-8, Mac OS Roman for classic ones.
struct ProtocolTextTests {
  @Test func macOSRomanWritesWhatItHasAndQuestionMarksForTheRest() {
    #expect(HotlineTextEncoding.macOSRoman.bytes("café ☕") == Array("caf".utf8) + [0x8E, 0x20, 0x3F])
  }

  @Test func utf8IsCutAtAWholeCharacter() {
    // "é" is two bytes and "😀" four, so a cut inside either leaves it out.
    #expect(HotlineTextEncoding.utf8.bytes("aé", limit: 2) == Array("a".utf8))
    #expect(HotlineTextEncoding.utf8.bytes("aé", limit: 3) == Array("aé".utf8))
    #expect(HotlineTextEncoding.utf8.bytes("a😀b", limit: 4) == Array("a".utf8))
    #expect(HotlineTextEncoding.utf8.bytes("a😀b", limit: 5) == Array("a😀".utf8))
    #expect(HotlineTextEncoding.utf8.bytes("abc", limit: 2) == Array("ab".utf8))
  }

  @Test func whatSomeoneSendsSaysHowTheyWrite() {
    #expect(HotlineTextEncoding.evidence(in: Array("plain".utf8)) == nil)
    #expect(HotlineTextEncoding.evidence(in: Array("Zoë".utf8)) == .utf8)
    #expect(HotlineTextEncoding.evidence(in: [0x5A, 0x6F, 0x91]) == .macOSRoman)
  }

  @Test func textFieldsAreWrittenInTheirEncodingAndReadBack() {
    let roman = HotlineTransactionField(type: .data, text: "Zoë", encoding: .macOSRoman)
    #expect(roman.data == [0x5A, 0x6F, 0x91])
    #expect(roman.getString() == "Zoë")

    let utf8 = HotlineTransactionField(type: .data, text: "Zoë 😀", encoding: .utf8)
    #expect(utf8.data == Array("Zoë 😀".utf8))
    #expect(utf8.getString() == "Zoë 😀")
  }

  @Test(arguments: [HotlineTextEncoding.utf8, .macOSRoman])
  func usersAreListedInEitherEncodingAndReadBack(encoding: HotlineTextEncoding) throws {
    let user = HotlineUser(id: 5, iconID: 414, status: 0x0002, name: "Zoë")
    let read = try #require(HotlineUser(from: user.encoded(textEncoding: encoding)))
    #expect(read.id == 5)
    #expect(read.iconID == 414)
    #expect(read.status == 0x0002)
    #expect(read.name == "Zoë")
  }
}
