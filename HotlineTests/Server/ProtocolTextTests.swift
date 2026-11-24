import Foundation
import Testing
@testable import Hotline

/// Text as the server writes it: UTF-8 for clients that write UTF-8, and for classic ones, Mac OS
/// Roman or Shift-JIS, or what another classic client wrote, as it wrote it.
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
    func evidence(_ text: String, in encoding: String.Encoding) -> HotlineTextEncoding.Evidence? {
      HotlineTextEncoding.evidence(in: Array(text.data(using: encoding)!))
    }
    #expect(evidence("plain", in: .utf8) == nil)
    #expect(evidence("Zoë", in: .utf8) == .utf8)
    #expect(evidence("こんにちは、元気？", in: .shiftJIS) == .japanese)
    #expect(evidence("了解しました", in: .shiftJIS) == .japanese)
    // An accent before a space can't be Shift-JIS, so it isn't Japanese.
    #expect(evidence("Un café, merci", in: .macOSRoman) == .notJapanese)
    // Short text that could be either says nothing more than that it's a classic client's: "très"
    // reads as "tr峻" in Shift-JIS, and a Japanese name may have no hiragana.
    #expect(evidence("très", in: .macOSRoman) == .classic)
    #expect(evidence("École", in: .macOSRoman) == .classic)
    #expect(evidence("山田", in: .shiftJIS) == .classic)
    // "ÇÃ" makes a hiragana in Shift-JIS, but not a quarter of what's said.
    #expect(evidence("ATENÇÃO", in: .macOSRoman) == .classic)
    // Cut off partway through a character at its end, it says nothing it wouldn't have.
    #expect(HotlineTextEncoding.evidence(in: [0x5A, 0x6F, 0x91]) == .classic)
  }

  @Test func shiftJISWritesWhatItHasAndIsCutAtAWholeCharacter() {
    #expect(HotlineTextEncoding.shiftJIS.bytes("こんにちは") == Array("こんにちは".data(using: .shiftJIS)!))
    #expect(HotlineTextEncoding.shiftJIS.bytes("café") == Array("caf?".utf8))
    // "こ" is two bytes, so a cut inside it leaves it out.
    #expect(HotlineTextEncoding.shiftJIS.bytes("aこ", limit: 2) == Array("a".utf8))
    #expect(HotlineTextEncoding.shiftJIS.bytes("aこ", limit: 3) == [0x61, 0x82, 0xB1])
    // Half-width katakana are one byte each.
    #expect(HotlineTextEncoding.shiftJIS.bytes("ﾊﾝｶｸ", limit: 3) == [0xCA, 0xDD, 0xB6])
  }

  @Test func whatClassicClientsWriteIsTidiedAsItWasWritten() {
    func sjis(_ text: String) -> [UInt8] {
      Array(text.data(using: .shiftJIS)!)
    }
    // Line breaks become carriage returns, and control characters go.
    #expect(HotlineServerText.classicText(sjis("山田\r\n花子\n\u{07}です"), in: .shiftJIS) == sjis("山田\r花子\rです"))
    // A name's one line, without spaces around it, cut before a character that doesn't fit whole.
    #expect(HotlineServerText.classicName(sjis("  山田\t太郎  "), limit: (characters: 3, bytes: 64), in: .shiftJIS) == sjis("山田"))
    #expect(HotlineServerText.classicName(sjis("山田"), limit: (characters: 64, bytes: 3), in: .shiftJIS) == sjis("山"))
    // A line of chat right-aligns the name in 13 bytes, as classic servers do.
    let named: [UInt8] = [0x0D] + [UInt8](repeating: 0x20, count: 9) + sjis("山田")
    let line: [UInt8] = named + Array(":  hi".utf8) + named + Array(":  there".utf8)
    #expect(HotlineServerText.classicChatLine(from: sjis("山田"), saying: Array("hi\r\rthere".utf8), emote: false, in: .shiftJIS) == line)
    let emote: [UInt8] = Array("\r *** ".utf8) + sjis("山田") + Array(" waves".utf8)
    #expect(HotlineServerText.classicChatLine(from: sjis("山田"), saying: Array("waves".utf8), emote: true, in: .shiftJIS) == emote)
  }

  @Test func whatSomeoneSaidGoesToClassicClientsAsTheyWroteIt() {
    // "春", in Shift-JIS, read before it's sure that it is, as Mac OS Roman.
    let original = Array("春".data(using: .shiftJIS)!)
    let said = HotlineServerText.Said(text: "èt", original: original, in: .macOSRoman)
    #expect(said.bytes(for: .macOSRoman) == original)
    #expect(said.bytes(for: .shiftJIS) == original)
    #expect(said.bytes(for: .utf8) == Array("èt".utf8))
    // A modern client's goes to everyone in their own encoding.
    let modern = HotlineServerText.Said("café")
    #expect(modern.bytes(for: .macOSRoman) == [0x63, 0x61, 0x66, 0x8E])
    #expect(modern.bytes(for: .shiftJIS) == Array("caf?".utf8))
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
