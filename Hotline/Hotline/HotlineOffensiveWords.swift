import Foundation

/// Swearing and slurs, found as whole words, so "classic" and "Scunthorpe" are left alone, however
/// they're spelled: stretched out, as "fuuuck" is, or with numbers and symbols for letters, as
/// "sh1t" is. Hidden, swearing is a cartoon's cursing, a grawlix, like #$%!, and slurs are dots,
/// since cartoon cursing would make light of them.
///
/// The app hides them where others' words show, while its Settings has it, and a server hides them
/// in what it sends, for everyone on it, while its host has it.
public enum HotlineOffensiveWords {
  /// Text with them hidden, as long as it was.
  public static func hidden(_ text: String) -> String {
    let replacements = self.replacements(in: text)
    guard !replacements.isEmpty else {
      return text
    }
    let hidden = NSMutableString(string: text)
    for (range, replacement) in replacements {
      hidden.replaceCharacters(in: range, with: replacement)
    }
    return hidden as String
  }

  /// What goes where each one is, from the last back, so each range is still where it was as the
  /// ones after it are replaced. Only its letters are covered: Markdown's marks inside it, which
  /// show it as one word styled in parts, as "sh**it**" is, stay, as do characters that show as
  /// nothing, which can't keep it from being found. Where a Markdown link goes is left alone, as
  /// it isn't shown, and changing it would break the link.
  public static func replacements(in text: String) -> [(range: NSRange, replacement: String)] {
    let string = text as NSString
    let whole = NSRange(location: 0, length: string.length)
    let addresses = self.linkAddresses.matches(in: text, range: whole).map(\.range)
    func isShown(_ range: NSRange) -> Bool {
      !addresses.contains { NSIntersectionRange($0, range).length > 0 }
    }
    var found = self.slurs.matches(in: text, range: whole).filter { isShown($0.range) }.map { match in
      let word = string.substring(with: match.range)
      return (range: match.range, replacement: self.covering(word, with: Array(repeating: "•", count: self.letters(of: word).count)))
    }
    for match in self.swearing.matches(in: text, range: whole) where isShown(match.range) && !found.contains(where: { NSIntersectionRange($0.range, match.range).length > 0 }) {
      let word = string.substring(with: match.range)
      let letters = self.letters(of: word)
      found.append((range: match.range, replacement: self.covering(word, with: Array(self.grawlix(for: letters, length: letters.count)))))
    }
    return found.sorted { $0.range.location > $1.range.location }
  }

  /// What can come between a word's letters, and leave it the same word: Markdown's marks for
  /// emphasis, strikethrough and code, which it's shown without, and characters that show as
  /// nothing, as a soft hyphen, a zero-width space and the joiners do.
  private static let between: Set<Unicode.Scalar> = ["*", "_", "~", "`", "\u{00AD}", "\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}"]

  /// Where Markdown links go, between the brackets around what's shown and the parentheses after.
  private static let linkAddresses = try! NSRegularExpression(pattern: "\\]\\([^)]*\\)")

  /// A word as it's shown, without what's between its letters.
  private static func letters(of word: String) -> String {
    String(String.UnicodeScalarView(word.unicodeScalars.filter { !self.between.contains($0) }))
  }

  /// A word's letters, each replaced by the next of `symbols`, with what's between them kept where
  /// it is, so it's as long as it was, and styled as it was.
  private static func covering(_ word: String, with symbols: [Character]) -> String {
    var symbols = symbols.makeIterator()
    var covered = ""
    for scalar in word.unicodeScalars {
      if self.between.contains(scalar) {
        covered.unicodeScalars.append(scalar)
      } else {
        covered.append(symbols.next() ?? "•")
      }
    }
    return covered
  }

  /// Cartoon cursing as long as a word: symbols that don't repeat side by side, ending with "!", the
  /// same for the same word each time, so a line doesn't change as it's shown again. Never "*",
  /// which in what a server sends, as Markdown, could make what's between two of them italic.
  static func grawlix(for word: String, length: Int) -> String {
    let symbols: [Character] = ["#", "$", "%", "@", "&"]
    // Picked at random, but from the word, so each word has its own, the same each time.
    var state = word.lowercased().unicodeScalars.reduce(UInt32(2_166_136_261)) { ($0 ^ $1.value) &* 16_777_619 }
    var previous = -1
    return String((0..<length).map { index -> Character in
      if index == length - 1 && length > 2 {
        return "!"
      }
      state = state &* 1_664_525 &+ 1_013_904_223
      var pick = Int(state >> 16) % symbols.count
      if pick == previous {
        pick = (pick + 1) % symbols.count
      }
      previous = pick
      return symbols[pick]
    })
  }

  // MARK: Words

  /// Swearing, in ROT13, so this file doesn't spell it out. Not the plural of the third word on the
  /// fourth line, which, as its letters can be typed more than once, would hide "assess".
  private static let swearing = Self.expression(for: """
    shpx shpxf shpxrq shpxre shpxref shpxvat shpxva shpxurnq shpxurnqf shpxsnpr shpxjvg shpxjvgf
    shpxhc shpxhcf zbgureshpxre zbgureshpxref zbgureshpxvat zbgureshpxva pyhfgreshpx fuvg fuvgf
    fuvggl fuvggvat fuvggrq fuvgurnq fuvgurnqf fuvgsnpr ohyyfuvg ubefrfuvg qvcfuvg qvcfuvgf
    ncrfuvg ongfuvg phag phagf nffubyr nffubyrf nff qhzonff qhzonffrf wnpxnff wnpxnffrf
    fznegnff ovgpu ovgpurf ovgpul ovgpuvat fbabsnovgpu qvpx qvpxf qvpxurnq qvpxurnqf pbpx pbpxf
    pbpxfhpxre pbpxfhpxref chffl chffvrf onfgneq onfgneqf juber juberf fyhg fyhgf fyhggl gjng
    gjngf jnaxre jnaxref cevpx cevpxf qbhpur qbhpuront qbhpurontf
    """)

  /// Slurs about who people are: their race, where they're from, who they love, or how their minds
  /// work. In ROT13, as above.
  private static let slurs = Self.expression(for: """
    avttre avttref avttn avttnf puvax puvaxf tbbx tbbxf fcvp fcvpf xvxr xvxrf jrgonpx jrgonpxf
    enturnq enturnqf gbjryurnq gbjryurnqf ornare ornaref wnc wncf cnxv cnxvf pbba pbbaf snttbg
    snttbgf snt sntf qlxr qlxrf genaal genaavrf ergneq ergneqf ergneqrq gneq gneqf
    """)

  /// Any of some words in ROT13, whole, however they're spelled out, in any case.
  private static func expression(for rot13: String) -> NSRegularExpression {
    let words = rot13.split(whereSeparator: \.isWhitespace).map(self.decoded)
    let alternatives = words.map(self.pattern(for:)).joined(separator: "|")
    // Not after or before a letter or a number, which would make it part of another word.
    return try! NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])(?:\(alternatives))(?![\\p{L}\\p{N}])", options: [.caseInsensitive])
  }

  /// A word's letters, each as many times over as it's typed, or as what stands in for it.
  private static func pattern(for word: String) -> String {
    word.map { letter in
      switch letter {
      case "a": "[a@4]+"
      case "e": "[e3]+"
      case "i": "[i1!]+"
      case "o": "[o0]+"
      case "s": "[s$5]+"
      default: "\(letter)+"
      }
    }.joined(separator: Self.betweenPattern)
  }

  /// Any of what can come between a word's letters, as a pattern.
  private static let betweenPattern = "[*_~`\\u00AD\\u200B-\\u200D\\u2060\\uFEFF]*"

  private static func decoded(_ word: Substring) -> String {
    String(String.UnicodeScalarView(word.unicodeScalars.map { scalar in
      switch scalar {
      case "a"..."m": Unicode.Scalar(scalar.value + 13)!
      case "n"..."z": Unicode.Scalar(scalar.value - 13)!
      default: scalar
      }
    }))
  }
}
