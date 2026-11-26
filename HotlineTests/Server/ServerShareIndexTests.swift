import Foundation
import Testing
@testable import Hotline

/// Reading the shared folder many items at a time, and the index kept of it, which must show
/// exactly what opening each item shows, to everyone, and reach nothing more.
@Suite(.serialized)
struct ServerShareIndexTests {
  /// Everyone, and everyone but those who can see into drop boxes.
  static let everything = HotlineServerShare.Asker(access: HotlineUserAccessOptions(rawValue: .max), person: "ada")
  static var outsider: HotlineServerShare.Asker {
    var access = HotlineUserAccessOptions(rawValue: .max)
    access.remove(.canViewDropBoxes)
    return HotlineServerShare.Asker(access: access, person: "bea")
  }

  /// A path from names, as a client sends it.
  static func path(_ names: String...) -> HotlineServerShare.Path {
    HotlineServerShare.Path(names.map { Array($0.utf8) })
  }

  /// A folder with something of everything a listing treats apart: hidden every way, aliases,
  /// types and creators, resource forks, links inside and out and into a drop box, a pipe,
  /// something that can't be read, a name with a colon, an upload that hasn't finished, and a
  /// file too big to send.
  static func trickyFolder() throws -> SharedFolder {
    let shared = try SharedFolder()
    try shared.file("Read Me.txt", "Hello")
    try shared.file("Folder/One.txt")
    try shared.file("Folder/Two.txt")
    try shared.file("Folder/Three/Deep.txt")
    try shared.file("Drop Box/Secret.txt", "Shh")
    try shared.file("Nested/Inner Drop Box/Deep.txt")
    try shared.file(".hidden.txt")
    try shared.file("Icon\r")
    try shared.file("Invisible.txt", invisible: true)
    let hiddenFolder = try shared.file("Invisible Folder/Inside.txt").deletingLastPathComponent()
    Self.setFinderInfo(of: hiddenFolder, flags: 0x40)
    let flagged = try shared.file("Flagged Hidden.txt")
    #expect(chflags(flagged.path(percentEncoded: false), UInt32(UF_HIDDEN)) == 0)
    Self.setFinderInfo(of: try shared.file("Alias.txt"), flags: 0x80)
    Self.setFinderInfo(of: try shared.file("Typed"), type: "TEXT", creator: "ttxt")
    let forked = try shared.file("With Fork.txt", "Data")
    let fork = [UInt8](repeating: 7, count: 300)
    #expect(setxattr(forked.path(percentEncoded: false), "com.apple.ResourceFork", fork, fork.count, 0, 0) == 0)
    try shared.link("Link to Read Me", to: "Read Me.txt")
    try shared.link("Link to Folder", to: "Folder")
    try shared.link("Link Outside", to: "/etc/hosts")
    try shared.link("Link into Drop Box", to: "Drop Box/Secret.txt")
    try shared.pipe("Pipe")
    let locked = try shared.file("Unreadable.txt")
    #expect(chmod(locked.path(percentEncoded: false), 0) == 0)
    try shared.file("Colon:Name.txt")
    let partial = try shared.file(".Coming.txt.hotline-upload", "Part")
    let partialFD = open(partial.path(percentEncoded: false), O_RDONLY)
    HotlineServerShare.setUploader("ada", on: partialFD)
    close(partialFD)
    let huge = shared.folder.appending(component: "Huge.bin")
    #expect(FileManager.default.createFile(atPath: huge.path(percentEncoded: false), contents: nil))
    let handle = try FileHandle(forWritingTo: huge)
    try handle.truncate(atOffset: UInt64(UInt32.max))
    try handle.close()
    return shared
  }

  static func setFinderInfo(of url: URL, type: String = "", creator: String = "", flags: UInt8 = 0) {
    var info = [UInt8](repeating: 0, count: 32)
    for (index, byte) in type.utf8.prefix(4).enumerated() {
      info[index] = byte
    }
    for (index, byte) in creator.utf8.prefix(4).enumerated() {
      info[4 + index] = byte
    }
    info[8] = flags
    #expect(setxattr(url.path(percentEncoded: false), "com.apple.FinderInfo", info, 32, 0, 0) == 0)
  }

  @Test func readingManyAtOnceListsJustWhatOpeningEachDoes() throws {
    let shared = try Self.trickyFolder()
    let share = try shared.share()
    let root = try #require(HotlineServerShare.Open(open(shared.folder.path(percentEncoded: false), O_RDONLY | O_DIRECTORY)))
    // The same names either way.
    let entries = try #require(share.entries(in: root.fd))
    #expect(Set(entries.map(\.name)) == Set(share.names(in: root.fd)))

    for asker in [Self.everything, Self.outsider] {
      for path in [Self.path(), Self.path("Folder"), Self.path("Nested"), Self.path("Folder", "Three"), Self.path("Drop Box")] {
        guard let place = try? share.place(path, as: asker), !(place.isInsideDropBox && !asker.seesDropBoxes) else {
          continue
        }
        let onlyPartial = place.isDropBox && !asker.seesDropBoxes
        let inBulk = share.items(in: place.folder, as: asker, onlyPartial: onlyPartial)
        let oneByOne = share.items(in: place.folder, as: asker, onlyPartial: onlyPartial, oneByOne: true)
        #expect(inBulk.items == oneByOne.items, "\(path.components.map { String(decoding: $0, as: UTF8.self) }) for \(asker.person)")
        #expect(inBulk.isChanging == oneByOne.isChanging)
      }
    }

    // And what's shown at the top is what's meant to be.
    let top = share.items(in: root, as: Self.everything, onlyPartial: false).items
    #expect(top.map(\.name) == [
      "Colon/Name.txt", "Coming.txt", "Drop Box", "Folder", "Link into Drop Box", "Link to Folder", "Link to Read Me", "Nested", "Read Me.txt",
      "Typed", "With Fork.txt",
    ])
    let byName = Dictionary(uniqueKeysWithValues: top.map { ($0.name, $0) })
    #expect(byName["Typed"]?.type == HotlineServerFileTypes.code("TEXT"))
    #expect(byName["Typed"]?.creator == HotlineServerFileTypes.code("ttxt"))
    #expect(byName["With Fork.txt"]?.resourceSize == 300)
    #expect(byName["Folder"]?.itemCount == 3)
    #expect(byName["Coming.txt"]?.isPartial == true)
    // A drop box shows as empty, and unchanged since it was made, to someone who can't see in.
    let outside = share.items(in: root, as: Self.outsider, onlyPartial: false).items
    let dropBox = try #require(outside.first { $0.name == "Drop Box" })
    #expect(dropBox.itemCount == 0 && dropBox.modified == dropBox.created)
    #expect(!outside.contains { $0.name == "Link into Drop Box" })
  }

  // MARK: - Records the Disk Gives Back

  /// A record as `getattrlistbulk` writes one, for a file, with attributes left out, an error, a
  /// name in its place or elsewhere, or cut short.
  static func record(
    name: [UInt8] = Array("File.txt".utf8), error: UInt32 = 0, leavingOut: [Int32] = [], nameOffset: Int32? = nil, cutBy: Int = 0
  ) -> [UInt8] {
    var common = attrgroup_t(truncatingIfNeeded: ATTR_CMN_RETURNED_ATTRS)
    for attribute in [ATTR_CMN_ERROR, ATTR_CMN_NAME, ATTR_CMN_OBJTYPE, ATTR_CMN_CRTIME, ATTR_CMN_MODTIME, ATTR_CMN_FNDRINFO, ATTR_CMN_FLAGS,
                      ATTR_CMN_USERACCESS, ATTR_CMN_FILEID] where !leavingOut.contains(attribute) {
      common |= attrgroup_t(truncatingIfNeeded: attribute)
    }
    func has(_ attribute: Int32) -> Bool {
      common & attrgroup_t(truncatingIfNeeded: attribute) != 0
    }
    var body: [UInt8] = []
    func put<T>(_ value: T) {
      withUnsafeBytes(of: value) { body += $0 }
    }
    let fileAttributes = attrgroup_t(truncatingIfNeeded: ATTR_FILE_DATALENGTH) | attrgroup_t(truncatingIfNeeded: ATTR_FILE_RSRCLENGTH)
    put(attribute_set_t(commonattr: common, volattr: 0, dirattr: 0, fileattr: fileAttributes, forkattr: 0))
    if has(ATTR_CMN_ERROR) {
      put(error)
    }
    var referenceAt: Int?
    if has(ATTR_CMN_NAME) {
      referenceAt = body.count
      put(attrreference_t(attr_dataoffset: 0, attr_length: 0))
    }
    if has(ATTR_CMN_OBJTYPE) {
      put(VREG.rawValue)
    }
    if has(ATTR_CMN_CRTIME) {
      put(timespec(tv_sec: 1_000, tv_nsec: 0))
    }
    if has(ATTR_CMN_MODTIME) {
      put(timespec(tv_sec: 2_000, tv_nsec: 0))
    }
    if has(ATTR_CMN_FNDRINFO) {
      body += [UInt8](repeating: 0, count: 32)
    }
    if has(ATTR_CMN_FLAGS) {
      put(UInt32(0))
    }
    if has(ATTR_CMN_USERACCESS) {
      put(UInt32(R_OK))
    }
    if has(ATTR_CMN_FILEID) {
      put(UInt64(42))
    }
    put(Int64(5))
    put(Int64(0))
    let nameAt = body.count
    body += name + [0]
    if let referenceAt {
      let reference = attrreference_t(attr_dataoffset: nameOffset ?? Int32(nameAt - referenceAt), attr_length: UInt32(name.count + 1))
      withUnsafeBytes(of: reference) { body.replaceSubrange(referenceAt..<(referenceAt + 8), with: $0) }
    }
    let record = withUnsafeBytes(of: UInt32(4 + body.count)) { Array($0) } + body
    return Array(record.dropLast(cutBy))
  }

  static func read(_ record: [UInt8]) -> HotlineServerShare.Record {
    record.withUnsafeBytes { HotlineServerShare.entry(in: $0) }
  }

  @Test func recordsAreReadOnlyWhenTheyHaveAllAListingNeeds() {
    guard case .entry(let entry, let accessKnown) = Self.read(Self.record()) else {
      Issue.record("A whole record wasn't read")
      return
    }
    #expect(entry.name == "File.txt" && entry.kind == .file && entry.dataSize == 5 && entry.fileID == 42 && accessKnown)
    // Anything a listing goes by, left out, has the folder read by opening each thing instead.
    for attribute in [ATTR_CMN_NAME, ATTR_CMN_OBJTYPE, ATTR_CMN_CRTIME, ATTR_CMN_MODTIME, ATTR_CMN_FNDRINFO, ATTR_CMN_FLAGS, ATTR_CMN_FILEID] {
      #expect(Self.read(Self.record(leavingOut: [attribute])) == .unusable)
    }
    // As does a name that isn't where its record is, or a record cut short.
    #expect(Self.read(Self.record(nameOffset: 10_000)) == .unusable)
    #expect(Self.read(Self.record(nameOffset: -100)) == .unusable)
    #expect(Self.read(Self.record(nameOffset: 0)) == .unusable)
    for cut in [8, 20, 40, 60, 80] {
      #expect(Self.read(Self.record(cutBy: Self.record().count - cut)) == .unusable)
    }
    // While a name that isn't UTF-8, or one the disk couldn't read, is left out, as before.
    #expect(Self.read(Self.record(name: [0xFF, 0xFE, 0x41])) == .skipped)
    #expect(Self.read(Self.record(error: UInt32(EACCES))) == .skipped)
    // And whether it can be read, left out, is asked of the disk.
    guard case .entry(_, let known) = Self.read(Self.record(leavingOut: [ATTR_CMN_USERACCESS])) else {
      Issue.record("A record without access wasn't read")
      return
    }
    #expect(!known)
  }

  @Test func aLinkThroughAFolderFinderHidesLeadsNowhere() throws {
    let shared = try SharedFolder()
    let inside = try shared.file("Invisible Folder/Secret.txt")
    Self.setFinderInfo(of: inside.deletingLastPathComponent(), flags: 0x40)
    try shared.link("Way In", to: "Invisible Folder/Secret.txt")
    try shared.link("Way Into Folder", to: "Invisible Folder")
    let share = try shared.share()
    #expect(try share.list(Self.path(), as: Self.everything).isEmpty)
    #expect(throws: HotlineServerShareFailure.notFound) {
      try share.outgoing(Array("Way In".utf8), in: Self.path(), as: Self.everything)
    }
    #expect(throws: HotlineServerShareFailure.notFound) {
      try share.list(Self.path("Way Into Folder"), as: Self.everything)
    }
  }
}
