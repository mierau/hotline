#if os(macOS)
import Foundation

/// The message board's posts, one to a row, the newest kept.
extension HotlineServerDatabase {
  /// How many posts are kept. Older ones go as new ones come.
  public static let boardPostsKept = 2_000

  /// The board's posts, the newest first, as many as `limit`, from before the post `before`, for
  /// reading a page at a time.
  public func boardPosts(limit: Int = HotlineServerDatabase.boardPostsKept, before: Int64? = nil) throws -> [HotlineServerBoardPost] {
    try self.rows(
      "SELECT id, posted, name, login, address, text, original, original_encoding FROM board_posts WHERE id < ?2 ORDER BY id DESC LIMIT ?1",
      [.integer(Int64(max(0, limit))), .integer(before ?? Int64.max)]
    ) { row in
      Self.boardPost(from: row)
    }
  }

  /// How many posts there are.
  public func countBoardPosts() throws -> Int {
    try self.rows("SELECT COUNT(*) FROM board_posts") { $0.int(0) }.first ?? 0
  }

  /// Puts a post at the top of the board, letting go of the oldest past `boardPostsKept`.
  func addBoardPost(name: String, login: String?, address: String?, said: HotlineServerText.Said, at posted: Date = .now) throws -> HotlineServerBoardPost {
    var post: HotlineServerBoardPost?
    try self.transaction {
      post = try self.writeBoardPost(name: name, login: login, address: address, said: said, at: posted)
    }
    guard let post else {
      throw Failure.sqlite(code: 1, message: "The post couldn't be saved.")
    }
    return post
  }

  /// Writes a post, in a transaction already going, as `addBoardPost` does, or a copy's.
  func writeBoardPost(name: String, login: String?, address: String?, said: HotlineServerText.Said, at posted: Date) throws -> HotlineServerBoardPost {
    try self.run(
      "INSERT INTO board_posts (posted, name, login, address, text, original, original_encoding) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
      [
        .double(posted.timeIntervalSince1970), .text(name), login.map(Value.text) ?? .null, address.map(Value.text) ?? .null,
        .text(said.text), said.original.map { .blob(Data($0)) } ?? .null,
        HotlineServerTextEncodingCode.code(for: said).map(Value.integer) ?? .null,
      ]
    )
    let id = try self.rows("SELECT last_insert_rowid()") { $0.int64(0) }.first ?? 0
    try self.run("DELETE FROM board_posts WHERE id <= ?1", [.integer(id - Int64(Self.boardPostsKept))])
    return HotlineServerBoardPost(id: id, posted: posted, name: name, login: login, address: address, said: said)
  }

  /// Takes a post off the board.
  public func deleteBoardPost(id: Int64) throws {
    try self.run("DELETE FROM board_posts WHERE id = ?1", [.integer(id)])
  }

  /// Takes every post off the board.
  public func clearBoard() throws {
    try self.run("DELETE FROM board_posts")
  }

  static func boardPost(from row: Row) -> HotlineServerBoardPost {
    HotlineServerBoardPost(
      id: row.int64(0),
      posted: Date(timeIntervalSince1970: row.double(1)),
      name: row.text(2) ?? "",
      login: row.text(3),
      address: row.text(4),
      said: HotlineServerTextEncodingCode.said(row.text(5) ?? "", original: row.blob(6), code: row.optionalInt64(7))
    )
  }
}
#endif
