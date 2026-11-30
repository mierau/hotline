#if os(macOS)
import Foundation
import NetSocket

/// Something in a server's news, as the protocol has it: a bundle, a folder of bundles and
/// categories, or a category, which holds articles, threaded by what each replies to. Hotline
/// shows bundles as categories, and categories as topics.
public struct HotlineServerNewsItem: Sendable, Equatable, Identifiable {
  public enum Kind: Int64, Sendable {
    /// A folder of bundles and categories, which Hotline shows as a category.
    case bundle = 2
    /// Articles, threaded, which Hotline shows as a topic.
    case category = 3
  }

  public let id: Int64
  /// What it's in, or 0 at the top of the news.
  public let parent: Int64
  public let kind: Kind
  public let name: String
  /// What's in it: bundles and categories in a bundle, articles in a category.
  public let count: Int
  /// A category's own number, which 1.9 clients keep what's been read in it by.
  let guid: Data
  /// How many articles have been posted to a category, and deleted from it, from 1, which 1.9
  /// clients tell new articles by.
  let posts: Int64
  let deletes: Int64
  /// How many feeds a topic's articles come from, which people can reply to, but not start threads
  /// beside, and whether any couldn't be checked last time, or waits for the host to check it.
  public internal(set) var feeds = 0
  public internal(set) var hasFeedProblem = false

  /// Whether only admins start threads in a topic, which everyone else replies to, as the host
  /// sets it. A topic with feeds always takes threads only from them, and admins.
  public internal(set) var onlyAdminsStartThreads = false

  /// Whether a topic's articles come from feeds.
  public var hasFeed: Bool {
    self.feeds > 0
  }
}

/// An article in a news category.
public struct HotlineServerNewsArticle: Sendable, Equatable, Identifiable {
  /// Its number in its category, from 1, never used again once it's deleted.
  public let number: Int64
  /// The article it replies to, or 0 for none.
  public let parent: Int64
  let title: HotlineServerText.Said
  /// Who posted it, by the name they showed then.
  public let poster: String
  public let login: String?
  public let address: String?
  public let posted: Date
  let flags: Int64
  /// What it says, which is only read when it's asked for, and how long it is.
  let body: HotlineServerText.Said?
  public let size: Int

  public var id: Int64 {
    self.number
  }

  /// Its title, as the host's shown it.
  public var titleText: String {
    self.title.text
  }

  /// What it says, as the host's shown it, once it's been read, with newlines for its line breaks.
  public var text: String? {
    self.body.map { $0.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
  }
}

/// News as clients read it: the 323 entries of a bundle's list, and a category's 321 list.
enum HotlineServerNewsWire {
  /// The only kind of article kept, and asked for.
  static let flavor = "text/plain"
  /// The most a name, title or poster can be, in bytes, as one byte gives its length.
  static let stringLimit = 255

  /// One item in a list of what's in a bundle, a 323 field: its kind, how much is in it, and for a
  /// category, its number and counts, then its name.
  static func entry(for item: HotlineServerNewsItem, in encoding: HotlineTextEncoding) -> Data {
    var entry = Data()
    entry.append(UInt16(item.kind.rawValue), endian: .big)
    entry.append(UInt16(clamping: item.count), endian: .big)
    if item.kind == .category {
      entry.append(item.guid.count == 16 ? item.guid : Data(count: 16))
      entry.append(UInt32(clamping: item.posts), endian: .big)
      entry.append(UInt32(clamping: item.deletes), endian: .big)
    }
    entry.append(contentsOf: Self.string(encoding.bytes(item.name, limit: Self.stringLimit)))
    return entry
  }

  /// A category's articles, as a 321 field: a header, then each article, thread by thread, each
  /// in posting order, followed at once by its replies, as 1.9 sends them, which clients rely on,
  /// to thread them. When they're too many for one field, the newest threads that fit are sent,
  /// whole, and of a thread too big for what's left, as much of it as fits, from its start, so its
  /// first article, and each reply's, comes before it.
  /// `hiding` changes each article that's sent as it's sent, so what isn't sent isn't changed.
  static func list(
    of articles: [HotlineServerNewsArticle], in encoding: HotlineTextEncoding, limit: Int = HotlineTransactionField.maximumDataSize,
    hiding: (HotlineServerNewsArticle) -> HotlineServerNewsArticle = { $0 }
  ) -> Data {
    let threads = Self.threads(of: articles)
    let calendar = Calendar(identifier: .gregorian)
    let header = 10
    var room = limit - header
    var count = 0
    var entries: [Int: Data] = [:]
    threads: for (index, thread) in threads.enumerated().reversed() {
      var data = Data()
      for article in thread {
        let entry = Self.entry(for: hiding(article), in: encoding, calendar: calendar)
        guard data.count + entry.count <= room else {
          if !data.isEmpty {
            entries[index] = data
          }
          break threads
        }
        data.append(entry)
        count += 1
      }
      room -= data.count
      entries[index] = data
    }
    var list = Data()
    list.append(UInt32(0), endian: .big)
    list.append(UInt32(count), endian: .big)
    list.append(contentsOf: [0, 0])
    for index in entries.keys.sorted() {
      list.append(entries[index] ?? Data())
    }
    return list
  }

  /// One article in a category's list: its number, date, what it replies to, its flags, its one
  /// flavor, its title and poster, then the flavor's name and its size.
  static func entry(for article: HotlineServerNewsArticle, in encoding: HotlineTextEncoding, calendar: Calendar = Calendar(identifier: .gregorian)) -> Data {
    var entry = Data()
    entry.append(UInt32(clamping: article.number), endian: .big)
    entry.append(Self.date(article.posted, calendar: calendar))
    entry.append(UInt32(clamping: article.parent), endian: .big)
    entry.append(UInt32(truncatingIfNeeded: article.flags), endian: .big)
    entry.append(UInt16(1), endian: .big)
    entry.append(contentsOf: Self.string(Array(article.title.bytes(for: encoding, limit: Self.stringLimit))))
    entry.append(contentsOf: Self.string(encoding.bytes(article.poster, limit: Self.stringLimit)))
    entry.append(contentsOf: Self.string(Array(Self.flavor.utf8)))
    entry.append(UInt16(clamping: article.size), endian: .big)
    return entry
  }

  /// A category's articles, thread by thread: each with no parent there, in posting order, then
  /// its replies, each followed by its own, in posting order. One that replies to an article
  /// that's gone starts a thread of its own.
  static func threads(of articles: [HotlineServerNewsArticle]) -> [[HotlineServerNewsArticle]] {
    let sorted = articles.sorted { $0.number < $1.number }
    let numbers = Set(sorted.map(\.number))
    var replies: [Int64: [HotlineServerNewsArticle]] = [:]
    var tops: [HotlineServerNewsArticle] = []
    for article in sorted {
      if article.parent != 0, article.parent != article.number, numbers.contains(article.parent) {
        replies[article.parent, default: []].append(article)
      } else {
        tops.append(article)
      }
    }
    var placed = Set<Int64>()
    var threads: [[HotlineServerNewsArticle]] = []
    for top in tops {
      var thread: [HotlineServerNewsArticle] = []
      // Without recursion, so a long chain of replies can't run the stack out.
      var stack = [top]
      while let article = stack.popLast() {
        guard placed.insert(article.number).inserted else {
          continue
        }
        thread.append(article)
        stack.append(contentsOf: (replies[article.number] ?? []).reversed())
      }
      threads.append(thread)
    }
    // Any caught in a loop of replies, as no server makes, go last, on their own.
    for article in sorted where !placed.contains(article.number) {
      placed.insert(article.number)
      threads.append([article])
    }
    return threads
  }

  /// A date as news has it: its year, 0, then the seconds since that year began, in the server's
  /// own time, as 1.9 sends them.
  static func date(_ date: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> Data {
    let year = calendar.component(.year, from: date)
    let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)) ?? date
    var data = Data()
    data.append(UInt16(clamping: year), endian: .big)
    data.append(UInt16(0), endian: .big)
    data.append(UInt32(clamping: Int(date.timeIntervalSince(start))), endian: .big)
    return data
  }

  /// Text with its length before it, in one byte, cut to fit.
  private static func string(_ bytes: [UInt8]) -> [UInt8] {
    let kept = bytes.prefix(Self.stringLimit)
    return [UInt8(kept.count)] + kept
  }
}
#endif
