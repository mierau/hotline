import Foundation

/// Swearing and slurs, found as whole words, so "classic" and "Scunthorpe" are left alone, however
/// they're spelled: stretched out, as "fuuuck" is, or with numbers and symbols for letters, as
/// "sh1t" is. Hidden, swearing is a cartoon's cursing, a grawlix, like #$%!, and slurs are dots,
/// since cartoon cursing would make light of them.
///
/// The app hides them where others' words show, while its Settings has it, and a server hides them
/// in what it sends, for everyone on it, while its host has it.
///
/// They're found in one pass over the text, so how long that takes grows only with how long the
/// text is, whatever's in it. A regular expression took minutes over a long line of "$", as it
/// tried every word from every "$".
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
    let scalars = Array(text.unicodeScalars)
    let found = self.words(in: scalars)
    guard !found.isEmpty else {
      return []
    }
    // Where each scalar starts, in UTF-16, as ranges count.
    var offsets: [Int] = []
    offsets.reserveCapacity(scalars.count + 1)
    var offset = 0
    for scalar in scalars {
      offsets.append(offset)
      offset += UTF16.width(scalar)
    }
    offsets.append(offset)
    let addresses = self.linkAddresses(in: text)
    let string = text as NSString
    var replacements: [(range: NSRange, replacement: String)] = []
    var address = 0
    for word in found {
      let range = NSRange(location: offsets[word.first], length: offsets[word.last + 1] - offsets[word.first])
      while address < addresses.count, NSMaxRange(addresses[address]) <= range.location {
        address += 1
      }
      if address < addresses.count, NSIntersectionRange(addresses[address], range).length > 0 {
        continue
      }
      let shown = string.substring(with: range)
      let letters = self.letters(of: shown)
      let symbols = word.isSlur ? Array(repeating: Character("•"), count: letters.count) : Array(self.grawlix(for: letters, length: letters.count))
      replacements.append((range, self.covering(shown, with: symbols)))
    }
    return replacements.reversed()
  }

  // MARK: Finding

  /// A word found, from its first scalar to its last.
  private struct Found {
    let first: Int
    let last: Int
    let isSlur: Bool
  }

  /// One letter of a word, as many times over as it's typed in a row, with only what can come
  /// between letters between them, so "ss", "s$" and "s*s" are each "s" twice.
  private struct Run {
    let letter: UInt8
    /// Its last scalar, and how many of its letters there are.
    var last: Int
    var count = 1
    /// The first of its letters a word can start at, as it isn't right after a letter or a
    /// number, and which of them that is, counting from 1.
    var start: Int?
    var startOrdinal = 1
    /// The last of its letters a word can end at, as no letter or number comes right after it,
    /// and which of them that is.
    var end: Int?
    var endOrdinal = 0
    /// Whether the next run comes right after it, with only what can come between letters between.
    var runsOn = false
  }

  /// Every word in the text, from the first: from each run a word can start at, the longest word
  /// that runs on from there and ends where no letter or number comes right after it, the next
  /// starting after it.
  private static func words(in scalars: [Unicode.Scalar]) -> [Found] {
    var runs = self.runs(of: scalars)
    var found: [Found] = []
    var counts: [Int] = []
    var index = 0
    while index < runs.count {
      guard let start = runs[index].start else {
        index += 1
        continue
      }
      var node = 0
      var best: (run: Int, isSlur: Bool)?
      var at = index
      counts.removeAll(keepingCapacity: true)
      while let next = self.trie[node].next[runs[at].letter] {
        node = next
        let run = runs[at]
        let before = at == index ? run.startOrdinal - 1 : 0
        counts.append(run.count - before)
        if let end = run.end, end >= start {
          for word in self.trie[node].words where self.fits(word.counts, counts, ending: run.endOrdinal - before) {
            // The longest, and a slur over swearing as long.
            if best?.run != at || word.isSlur {
              best = (at, word.isSlur)
            }
          }
        }
        guard run.runsOn, at + 1 < runs.count else {
          break
        }
        at += 1
      }
      guard let best, let end = runs[best.run].end else {
        index += 1
        continue
      }
      found.append(Found(first: start, last: end, isSlur: best.isSlur))
      index = best.run + 1
      // One that ends partway through a run, as "@ss" does in "@ss$p", leaves the rest of it to
      // start another, from the first of its letters that isn't right after a letter or number.
      let run = runs[best.run]
      if end < run.last {
        var ordinal = run.endOrdinal
        for scalar in (end + 1)...run.last where self.letter(for: scalars[scalar]) != nil {
          ordinal += 1
          if !self.isLetterOrNumber(scalars[scalar - 1]) {
            runs[best.run].start = scalar
            runs[best.run].startOrdinal = ordinal
            // It already ended at its last letter a word can end at.
            runs[best.run].end = nil
            index = best.run
            break
          }
        }
      }
    }
    return found
  }

  /// Whether a word with each of its letters typed at least `wanted` times over fits runs typed
  /// `typed` times over, with as many of the last as come before where it can end, `ending`.
  private static func fits(_ wanted: [Int], _ typed: [Int], ending: Int) -> Bool {
    for (index, count) in wanted.enumerated() where count > (index == wanted.count - 1 ? ending : typed[index]) {
      return false
    }
    return true
  }

  /// The runs of letters in the text, in one pass.
  private static func runs(of scalars: [Unicode.Scalar]) -> [Run] {
    var runs: [Run] = []
    // Whether the last run can go on, as nothing but what can come between letters has come since.
    var isOpen = false
    // Whether the scalar before was a letter of the last run.
    var isAfterLetter = false
    for (index, scalar) in scalars.enumerated() {
      if isAfterLetter, !self.isLetterOrNumber(scalar) {
        runs[runs.count - 1].end = index - 1
        runs[runs.count - 1].endOrdinal = runs[runs.count - 1].count
      }
      guard let letter = self.letter(for: scalar) else {
        isAfterLetter = false
        if !self.isBetween(scalar) {
          isOpen = false
        }
        continue
      }
      let canStart = index == 0 || !self.isLetterOrNumber(scalars[index - 1])
      if isOpen, runs[runs.count - 1].letter == letter {
        runs[runs.count - 1].count += 1
        runs[runs.count - 1].last = index
        if runs[runs.count - 1].start == nil, canStart {
          runs[runs.count - 1].start = index
          runs[runs.count - 1].startOrdinal = runs[runs.count - 1].count
        }
      } else {
        if isOpen {
          runs[runs.count - 1].runsOn = true
        }
        runs.append(Run(letter: letter, last: index, start: canStart ? index : nil))
        isOpen = true
      }
      isAfterLetter = true
    }
    if isAfterLetter {
      runs[runs.count - 1].end = scalars.count - 1
      runs[runs.count - 1].endOrdinal = runs[runs.count - 1].count
    }
    return runs
  }

  /// The letter a scalar is, lowercased, or stands in for: "@" and "4" for "a", "3" for "e", "1"
  /// and "!" for "i", "0" for "o", and "$" and "5" for "s". Nil for one that's none of them.
  private static func letter(for scalar: Unicode.Scalar) -> UInt8? {
    switch scalar {
    case "a"..."z":
      UInt8(scalar.value)
    case "A"..."Z":
      UInt8(scalar.value + 0x20)
    case "@", "4":
      UInt8(ascii: "a")
    case "3":
      UInt8(ascii: "e")
    case "1", "!":
      UInt8(ascii: "i")
    case "0":
      UInt8(ascii: "o")
    case "$", "5":
      UInt8(ascii: "s")
    // The long s and the kelvin sign, which are "s" and "k" in any case.
    case "\u{017F}":
      UInt8(ascii: "s")
    case "\u{212A}":
      UInt8(ascii: "k")
    default:
      nil
    }
  }

  /// Whether a scalar is a letter or a number, in any script, which a word can't come right after or
  /// before, as it'd be part of another word then.
  private static func isLetterOrNumber(_ scalar: Unicode.Scalar) -> Bool {
    if scalar.isASCII {
      return ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
    }
    switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber:
      return true
    default:
      return false
    }
  }

  /// What can come between a word's letters, and leave it the same word: Markdown's marks for
  /// emphasis, strikethrough and code, which it's shown without, and characters that show as
  /// nothing, as a soft hyphen, a zero-width space and the joiners do.
  private static func isBetween(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar {
    case "*", "_", "~", "`", "\u{00AD}", "\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}":
      true
    default:
      false
    }
  }

  /// Where Markdown links go, in UTF-16, from the "](" after what's shown to the next ")", in order.
  private static func linkAddresses(in text: String) -> [NSRange] {
    let units = Array(text.utf16)
    // Where the next ")" is from each place, found from the end, so each is found once.
    var nextClose = [Int](repeating: -1, count: units.count + 1)
    for index in stride(from: units.count - 1, through: 0, by: -1) {
      nextClose[index] = units[index] == 0x29 ? index : nextClose[index + 1]
    }
    var addresses: [NSRange] = []
    var index = 0
    while index + 1 < units.count {
      if units[index] == 0x5D, units[index + 1] == 0x28, nextClose[index + 2] >= 0 {
        let close = nextClose[index + 2]
        addresses.append(NSRange(location: index, length: close - index + 1))
        index = close + 1
      } else {
        index += 1
      }
    }
    return addresses
  }

  // MARK: Hiding

  /// A word as it's shown, without what's between its letters.
  private static func letters(of word: String) -> String {
    String(String.UnicodeScalarView(word.unicodeScalars.filter { !self.isBetween($0) }))
  }

  /// A word's letters, each replaced by the next of `symbols`, with what's between them kept where
  /// it is, so it's as long as it was, and styled as it was.
  private static func covering(_ word: String, with symbols: [Character]) -> String {
    var symbols = symbols.makeIterator()
    var covered = ""
    for scalar in word.unicodeScalars {
      if self.isBetween(scalar) {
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

  /// The words, by their letters, each run of one letter a step, as a run of text is, and at the
  /// end of each, how many times over each of its letters is typed, at least.
  private struct Node: Sendable {
    var next: [UInt8: Int] = [:]
    var words: [Word] = []
  }

  private struct Word: Sendable {
    let counts: [Int]
    let isSlur: Bool
  }

  private static let trie: [Node] = {
    var nodes = [Node()]
    func add(_ rot13: String, isSlur: Bool) {
      for word in rot13.split(whereSeparator: \.isWhitespace).map(Self.decoded) {
        var letters: [UInt8] = []
        var counts: [Int] = []
        for letter in word.utf8 {
          if letters.last == letter {
            counts[counts.count - 1] += 1
          } else {
            letters.append(letter)
            counts.append(1)
          }
        }
        var node = 0
        for letter in letters {
          if let next = nodes[node].next[letter] {
            node = next
          } else {
            nodes.append(Node())
            nodes[node].next[letter] = nodes.count - 1
            node = nodes.count - 1
          }
        }
        nodes[node].words.append(Word(counts: counts, isSlur: isSlur))
      }
    }
    add(Self.slurs, isSlur: true)
    add(Self.swearing, isSlur: false)
    return nodes
  }()

  /// Swearing, in ROT13, so this file doesn't spell it out. Not the plural of the third word on the
  /// fourth line, which, as its letters can be typed more than once, would hide "assess".
  private static let swearing = """
    shpx shpxf shpxrq shpxre shpxref shpxvat shpxva shpxurnq shpxurnqf shpxsnpr shpxjvg shpxjvgf
    shpxhc shpxhcf zbgureshpxre zbgureshpxref zbgureshpxvat zbgureshpxva pyhfgreshpx fuvg fuvgf
    fuvggl fuvggvat fuvggrq fuvgurnq fuvgurnqf fuvgsnpr ohyyfuvg ubefrfuvg qvcfuvg qvcfuvgf
    ncrfuvg ongfuvg phag phagf nffubyr nffubyrf nff qhzonff qhzonffrf wnpxnff wnpxnffrf
    fznegnff ovgpu ovgpurf ovgpul ovgpuvat fbabsnovgpu qvpx qvpxf qvpxurnq qvpxurnqf pbpx pbpxf
    pbpxfhpxre pbpxfhpxref chffl chffvrf onfgneq onfgneqf juber juberf fyhg fyhgf fyhggl gjng
    gjngf jnaxre jnaxref cevpx cevpxf qbhpur qbhpuront qbhpurontf
    """

  /// Slurs about who people are: their race, where they're from, who they love, or how their minds
  /// work. In ROT13, as above.
  private static let slurs = """
    avttre avttref avttn avttnf puvax puvaxf tbbx tbbxf fcvp fcvpf xvxr xvxrf jrgonpx jrgonpxf
    enturnq enturnqf gbjryurnq gbjryurnqf ornare ornaref wnc wncf cnxv cnxvf pbba pbbaf snttbg
    snttbgf snt sntf qlxr qlxrf genaal genaavrf ergneq ergneqf ergneqrq gneq gneqf
    """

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
