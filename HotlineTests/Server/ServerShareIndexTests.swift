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

  // MARK: - The Index

  @Test func listingsFromTheIndexAreJustWhatReadingFreshShows() throws {
    let shared = try Self.trickyFolder()
    let share = try shared.share()
    for asker in [Self.everything, Self.outsider] {
      for path in [Self.path(), Self.path("Folder"), Self.path("Nested"), Self.path("Folder", "Three"), Self.path("Drop Box")] {
        guard let place = try? share.place(path, as: asker), !(place.isInsideDropBox && !asker.seesDropBoxes) else {
          continue
        }
        let fresh = share.items(in: place.folder, as: asker, onlyPartial: place.isDropBox && !asker.seesDropBoxes, oneByOne: true).items
        // Once as it's read and kept, and again from what's kept.
        #expect(try share.list(path, as: asker) == fresh)
        #expect(try share.list(path, as: asker) == fresh)
      }
    }
  }

  @Test func aFolderListedAgainIsntReadAgainUntilItChanges() throws {
    let shared = try SharedFolder()
    try shared.file("One.txt")
    let share = try shared.share()
    #expect(try share.list(Self.path(), as: Self.everything).map(\.name) == ["One.txt"])
    #expect(try share.list(Self.path(), as: Self.everything).map(\.name) == ["One.txt"])
    #expect(share.index.reads == 1)
    // Something added from outside is there at once, as the folder's changed.
    try shared.file("Two.txt")
    #expect(try share.list(Self.path(), as: Self.everything).map(\.name) == ["One.txt", "Two.txt"])
    #expect(share.index.reads == 2)
    // And found at once by name.
    #expect(try share.info(of: Array("Two.txt".utf8), in: Self.path(), as: Self.everything).item.name == "Two.txt")
    try FileManager.default.removeItem(at: shared.folder.appending(component: "One.txt"))
    #expect(try share.list(Self.path(), as: Self.everything).map(\.name) == ["Two.txt"])
    #expect(throws: HotlineServerShareFailure.notFound) {
      try share.info(of: Array("One.txt".utf8), in: Self.path(), as: Self.everything)
    }
  }

  @Test func whatTheServerChangesInAFolderShowsInTheOneItsIn() throws {
    let shared = try SharedFolder()
    try shared.file("Folder/One.txt")
    let share = try shared.share()
    #expect(try share.list(Self.path(), as: Self.everything).first?.itemCount == 1)
    _ = try share.makeFolder(named: "New", in: Self.path("Folder"), as: Self.everything)
    #expect(try share.list(Self.path(), as: Self.everything).first?.itemCount == 2)
    _ = try share.trash(Array("One.txt".utf8), in: Self.path("Folder"), as: Self.everything)
    #expect(try share.list(Self.path(), as: Self.everything).first?.itemCount == 1)
  }

  @Test func aFolderReplacedOrMovedIsntTakenForWhatWasThere() throws {
    let shared = try SharedFolder()
    try shared.file("Folder/Old.txt")
    try shared.file("Other/Inside.txt")
    let share = try shared.share()
    #expect(try share.list(Self.path("Folder"), as: Self.everything).map(\.name) == ["Old.txt"])
    #expect(try share.list(Self.path("Other"), as: Self.everything).map(\.name) == ["Inside.txt"])
    // One deleted and made again, by the same name, which may have its inode.
    try FileManager.default.removeItem(at: shared.folder.appending(component: "Folder"))
    try shared.file("Folder/New.txt")
    #expect(try share.list(Self.path("Folder"), as: Self.everything).map(\.name) == ["New.txt"])
    // One moved into another.
    try FileManager.default.moveItem(at: shared.folder.appending(component: "Other"), to: shared.folder.appending(path: "Folder/Other"))
    #expect(try share.list(Self.path(), as: Self.everything).map(\.name) == ["Folder"])
    #expect(try share.list(Self.path("Folder"), as: Self.everything).map(\.name) == ["New.txt", "Other"])
    #expect(try share.list(Self.path("Folder", "Other"), as: Self.everything).map(\.name) == ["Inside.txt"])
    #expect(throws: HotlineServerShareFailure.notFound) {
      try share.list(Self.path("Other"), as: Self.everything)
    }
  }

  @Test func unwatchedFoldersAreKeptForAMoment() async throws {
    let shared = try SharedFolder()
    let file = try shared.file("Growing.txt", "Hi")
    let share = try shared.share()
    share.index.setUnwatchedFor(.milliseconds(300))
    #expect(try share.list(Self.path(), as: Self.everything).first?.dataSize == 2)
    // Grown where it is, which doesn't change its folder.
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("lo".utf8))
    try handle.close()
    try await Task.sleep(for: .milliseconds(400))
    #expect(try share.list(Self.path(), as: Self.everything).first?.dataSize == 4)
  }

  @Test func theIndexKeepsToItsCapAndListsAllTheSame() throws {
    let shared = try SharedFolder()
    for folder in 0..<10 {
      try shared.file("Folder \(folder)/A.txt")
      try shared.file("Folder \(folder)/B.txt")
    }
    let share = try shared.share()
    share.index.setCap(6)
    for _ in 0..<2 {
      for folder in 0..<10 {
        #expect(try share.list(Self.path("Folder \(folder)"), as: Self.everything).map(\.name) == ["A.txt", "B.txt"])
        #expect(share.index.size <= 6)
      }
    }
    // A folder with more than the cap is read each time, and never kept.
    #expect(try share.list(Self.path(), as: Self.everything).count == 10)
    #expect(share.index.size <= 6)
  }

  // MARK: - Watching

  /// Grows a file where it is, which doesn't change the folder it's in.
  static func grow(_ file: URL, by text: String) throws {
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
    try handle.close()
  }

  @Test func changesFromOutsideShowWithinAMomentWhileWatched() async throws {
    let shared = try SharedFolder()
    let file = try shared.file("Growing.txt", "Hi")
    try shared.file("Folder/One.txt")
    let share = try shared.share()
    share.startIndexing()
    defer { share.stopIndexing() }
    #expect(share.isWatched)
    #expect(try share.list(Self.path(), as: Self.everything).map(\.dataSize) == [0, 2])
    // Grown where it is, as the folder it's in doesn't change.
    try Self.grow(file, by: "llo")
    let grown = await eventually { (try? share.list(Self.path(), as: Self.everything).last?.dataSize) == 5 ? true : nil }
    #expect(grown == true)
    // Something put in a folder, as the one it's in says how much is in it.
    try shared.file("Folder/Two.txt")
    let counted = await eventually { (try? share.list(Self.path(), as: Self.everything).first?.itemCount) == 2 ? true : nil }
    #expect(counted == true)
  }

  @Test func everythingSharedIsReadAheadOnceItsWatched() async throws {
    let shared = try SharedFolder()
    for folder in 0..<20 {
      try shared.file("Folder \(folder)/Inside/File.txt")
    }
    try shared.file("Hidden/Inside.txt")
    Self.setFinderInfo(of: shared.folder.appending(component: "Hidden"), flags: 0x40)
    let share = try shared.share()
    // Once the file system's told of all that, so none of it marks what's been read.
    try await Task.sleep(for: .milliseconds(300))
    share.startIndexing()
    defer { share.stopIndexing() }
    // The top, each folder in it, and each folder in those, but nothing Finder hides.
    let read = await eventually { share.index.reads >= 41 ? share.index.reads : nil }
    #expect(read == 41)
    // So nothing more's read to list them.
    #expect(try share.list(Self.path("Folder 7", "Inside"), as: Self.everything).map(\.name) == ["File.txt"])
    #expect(share.index.reads == 41)
  }

  @Test func theSharedFolderIsStillWatchedOnceItsRenamed() async throws {
    let shared = try SharedFolder()
    let share = try shared.share()
    try shared.file("Growing.txt", "Hi")
    share.startIndexing()
    defer { share.stopIndexing() }
    #expect(try share.list(Self.path(), as: Self.everything).first?.dataSize == 2)
    let moved = shared.folder.deletingLastPathComponent().appending(component: "Renamed")
    try FileManager.default.moveItem(at: shared.folder, to: moved)
    defer { try? FileManager.default.moveItem(at: moved, to: shared.folder) }
    // Once it's followed to where it is now, and what's kept is read again, and kept.
    try await Task.sleep(for: .milliseconds(700))
    #expect(try share.list(Self.path(), as: Self.everything).first?.dataSize == 2)
    let reads = share.index.reads
    #expect(try share.list(Self.path(), as: Self.everything).first?.dataSize == 2)
    #expect(share.index.reads == reads)
    // So a change heard of from where it is now is all that shows it.
    try Self.grow(moved.appending(component: "Growing.txt"), by: "llo")
    let grown = await eventually { (try? share.list(Self.path(), as: Self.everything).first?.dataSize) == 5 ? true : nil }
    #expect(grown == true)
  }

  @Test func stoppingForgetsWhatsKept() async throws {
    let shared = try SharedFolder()
    try shared.file("Folder/One.txt")
    let share = try shared.share()
    share.startIndexing()
    // Kept, once the file system's said all it will of what was just made.
    let kept = await eventually { (try? share.list(Self.path(), as: Self.everything)) != nil && share.index.size > 0 ? true : nil }
    #expect(kept == true)
    share.stopIndexing()
    #expect(!share.isWatched)
    #expect(share.index.size == 0)
  }

  @Test func aServerIndexesWhatItSharesOnlyWhileItsOnWithFilesOn() async throws {
    let shared = try SharedFolder()
    try shared.file("Read Me.txt")
    let local = try await ServerFilesTests.serve(shared)
    let share = try #require(await local.server.sharedFolder)
    #expect(share.isWatched)
    var off = local.configuration
    off.files.isOn = false
    try await local.server.update(off)
    #expect(!share.isWatched)
    try await local.server.update(local.configuration)
    #expect(share.isWatched)
    await local.stop()
    #expect(!share.isWatched)
  }

  // MARK: - What the Index Can't Be Used to Reach

  @Test func aKeptFolderSwappedForALinkOutsideLeadsNowhere() throws {
    let shared = try SharedFolder()
    try shared.file("Folder/Inside.txt")
    let share = try shared.share()
    #expect(try share.list(Self.path(), as: Self.everything).map(\.name) == ["Folder"])
    #expect(try share.list(Self.path("Folder"), as: Self.everything).map(\.name) == ["Inside.txt"])
    try FileManager.default.removeItem(at: shared.folder.appending(component: "Folder"))
    try shared.link("Folder", to: "/etc")
    #expect(try share.list(Self.path(), as: Self.everything).isEmpty)
    #expect(throws: HotlineServerShareFailure.notFound) {
      try share.list(Self.path("Folder"), as: Self.everything)
    }
    #expect(throws: HotlineServerShareFailure.notFound) {
      try share.info(of: Array("hosts".utf8), in: Self.path("Folder"), as: Self.everything)
    }
  }

  @Test func aFolderRenamedIntoADropBoxIsClosedAtOnce() throws {
    let shared = try SharedFolder()
    try shared.file("Stuff/Secret.txt")
    let share = try shared.share()
    #expect(try share.list(Self.path("Stuff"), as: Self.outsider).map(\.name) == ["Secret.txt"])
    #expect(try share.list(Self.path(), as: Self.outsider).first?.itemCount == 1)
    try FileManager.default.moveItem(at: shared.folder.appending(component: "Stuff"), to: shared.folder.appending(component: "Stuff Drop Box"))
    let top = try share.list(Self.path(), as: Self.outsider)
    #expect(top.map(\.name) == ["Stuff Drop Box"])
    #expect(top.first?.itemCount == 0)
    #expect(try share.list(Self.path("Stuff Drop Box"), as: Self.outsider).isEmpty)
    #expect(throws: HotlineServerShareFailure.dropBox) {
      try share.info(of: Array("Secret.txt".utf8), in: Self.path("Stuff Drop Box"), as: Self.outsider)
    }
    // While someone who can see in still sees it all.
    #expect(try share.list(Self.path("Stuff Drop Box"), as: Self.everything).map(\.name) == ["Secret.txt"])
  }

  @Test func aWatchedIndexReachesNothingOutsideOrHiddenOrInADropBox() async throws {
    let shared = try Self.trickyFolder()
    let share = try shared.share()
    share.startIndexing()
    defer { share.stopIndexing() }
    _ = await eventually { share.index.reads >= 7 ? true : nil }
    // A link made after it's all read, into a drop box, and one leading outside.
    try shared.link("Later into Drop Box", to: "Drop Box")
    try shared.link("Later Outside", to: "/private/etc")
    let outsider = Self.outsider
    let bytes: (String) -> [UInt8] = { Array($0.utf8) }

    // Nothing above the shared folder, however it's spelled.
    for path in [Self.path(".."), Self.path("..", ".."), Self.path("Folder", "..", ".."), Self.path("/"), Self.path("/etc"), Self.path("."),
                 Self.path("Later Outside"), Self.path("Link Outside")] {
      #expect(throws: HotlineServerShareFailure.notFound) {
        try share.list(path, as: Self.everything)
      }
    }
    for name in ["..", "/etc/hosts", "../Trash", "hosts", "Link Outside", "Later Outside"] {
      #expect(throws: HotlineServerShareFailure.notFound) {
        try share.info(of: bytes(name), in: Self.path(), as: Self.everything)
      }
      #expect(throws: HotlineServerShareFailure.notFound) {
        try share.outgoing(bytes(name), in: Self.path(), as: Self.everything)
      }
    }
    // Nothing hidden, by its name or what reads as it.
    for name in [".hidden.txt", "Icon\r", "Invisible.txt", "Flagged Hidden.txt", "Alias.txt", ".Coming.txt.hotline-upload", "Pipe", "Unreadable.txt"] {
      #expect(throws: HotlineServerShareFailure.notFound) {
        try share.outgoing(bytes(name), in: Self.path(), as: Self.everything)
      }
    }
    #expect(throws: HotlineServerShareFailure.notFound) {
      try share.list(Self.path("Invisible Folder"), as: Self.everything)
    }
    // Into a drop box, for someone who can't see in: not through it, not by a link to it or what's
    // in it, and not by how much is in it.
    #expect(try share.list(Self.path("Drop Box"), as: outsider).isEmpty)
    for (name, path) in [("Secret.txt", Self.path("Drop Box")), ("Deep.txt", Self.path("Nested", "Inner Drop Box"))] {
      #expect(throws: HotlineServerShareFailure.dropBox) {
        try share.info(of: bytes(name), in: path, as: outsider)
      }
      #expect(throws: HotlineServerShareFailure.dropBox) {
        try share.outgoing(bytes(name), in: path, as: outsider)
      }
    }
    #expect(throws: HotlineServerShareFailure.dropBox) {
      try share.list(Self.path("Later into Drop Box"), as: outsider)
    }
    #expect(throws: HotlineServerShareFailure.dropBox) {
      try share.outgoing(bytes("Link into Drop Box"), in: Self.path(), as: outsider)
    }
    let top = try share.list(Self.path(), as: outsider)
    #expect(!top.contains { $0.name == "Link into Drop Box" || $0.name == "Later into Drop Box" || $0.name == "Later Outside" })
    let dropBox = try #require(top.first { $0.name == "Drop Box" })
    #expect(dropBox.itemCount == 0 && dropBox.modified == dropBox.created)
    // While someone who can see in sees it all, from the same index.
    #expect(try share.list(Self.path("Drop Box"), as: Self.everything).map(\.name) == ["Secret.txt"])
    #expect(try share.list(Self.path(), as: Self.everything).contains { $0.name == "Later into Drop Box" })
  }

  @Test func dropBoxesStayClosedHoweverTheyComeToBe() async throws {
    let shared = try SharedFolder()
    try shared.file("Drop Box/Inner/Secret.txt")
    try shared.file("Stuff/Plans.txt")
    try shared.file("Parent/Child/Deep.txt")
    let share = try shared.share()
    share.startIndexing()
    defer { share.stopIndexing() }
    // All of it read and kept, as someone who can see in has it.
    for path in [Self.path("Drop Box", "Inner"), Self.path("Stuff"), Self.path("Parent", "Child")] {
      _ = try share.list(path, as: Self.everything)
    }
    // A link to a folder inside the drop box, made afterwards.
    try shared.link("Shortcut", to: "Drop Box/Inner")
    #expect(throws: HotlineServerShareFailure.dropBox) {
      try share.list(Self.path("Shortcut"), as: Self.outsider)
    }
    #expect(throws: HotlineServerShareFailure.dropBox) {
      try share.info(of: Array("Secret.txt".utf8), in: Self.path("Shortcut"), as: Self.outsider)
    }
    // A folder moved into the drop box, rather than renamed to be one.
    try FileManager.default.moveItem(at: shared.folder.appending(component: "Stuff"), to: shared.folder.appending(path: "Drop Box/Stuff"))
    #expect(throws: HotlineServerShareFailure.dropBox) {
      try share.list(Self.path("Drop Box", "Stuff"), as: Self.outsider)
    }
    // A folder renamed to be one, with a folder in it kept.
    try FileManager.default.moveItem(at: shared.folder.appending(component: "Parent"), to: shared.folder.appending(component: "Parent Drop Box"))
    #expect(throws: HotlineServerShareFailure.dropBox) {
      try share.list(Self.path("Parent Drop Box", "Child"), as: Self.outsider)
    }
    #expect(throws: HotlineServerShareFailure.dropBox) {
      try share.outgoing(Array("Deep.txt".utf8), in: Self.path("Parent Drop Box", "Child"), as: Self.outsider)
    }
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

  @Test func somethingHiddenWhileWatchedLeavesTheListingInAMoment() async throws {
    let shared = try SharedFolder()
    let file = try shared.file("Read Me.txt")
    try shared.file("Other.txt")
    let share = try shared.share()
    share.startIndexing()
    defer { share.stopIndexing() }
    #expect(try share.list(Self.path(), as: Self.everything).map(\.name) == ["Other.txt", "Read Me.txt"])
    // By Finder's own flag, which doesn't change the folder it's in.
    Self.setFinderInfo(of: file, flags: 0x40)
    let gone = await eventually { (try? share.list(Self.path(), as: Self.everything).map(\.name)) == ["Other.txt"] ? true : nil }
    #expect(gone == true)
    // And by the file system's.
    #expect(chflags(shared.folder.appending(component: "Other.txt").path(percentEncoded: false), UInt32(UF_HIDDEN)) == 0)
    let hidden = await eventually { (try? share.list(Self.path(), as: Self.everything).isEmpty) == true ? true : nil }
    #expect(hidden == true)
  }

  @Test func whatsReadAsItChangesIsntKept() throws {
    let shared = try SharedFolder()
    let index = HotlineServerShareIndex()
    let folder = try #require(HotlineServerShare.Open(open(shared.folder.path(percentEncoded: false), O_RDONLY | O_DIRECTORY)))
    let contents = HotlineServerShare.Contents(items: [], links: [])
    // Marked while it's read, everything marked, or watching started or stopped.
    let changes: [() -> Void] = [{ index.changed(folder.fd) }, { index.changedAll() }, { index.isWatching = true }, { index.isWatching = false }]
    for change in changes {
      let identity = try #require(index.willRead(folder.fd))
      change()
      index.keep(identity, names: [], contents: contents, folders: [], subfolders: [], isLocal: true)
      #expect(index.folder(folder.fd) == nil)
    }
    // While one read as nothing changes is.
    let identity = try #require(index.willRead(folder.fd))
    index.keep(identity, names: [], contents: contents, folders: [], subfolders: [], isLocal: true)
    #expect(index.folder(folder.fd) != nil)
  }

  @Test func aFolderThatCantBeReadWhollyIsntKept() throws {
    let shared = try SharedFolder()
    try shared.file("Folder/One.txt")
    let share = try shared.share()
    let folder = shared.folder.appending(component: "Folder").path(percentEncoded: false)
    // Readable, but nothing in it can be looked at.
    #expect(chmod(folder, 0o444) == 0)
    defer { chmod(folder, 0o755) }
    let reads = share.index.reads
    #expect((try? share.list(Self.path("Folder"), as: Self.everything))?.isEmpty ?? true)
    #expect(share.index.reads == reads)
    #expect(chmod(folder, 0o755) == 0)
    #expect(try share.list(Self.path("Folder"), as: Self.everything).map(\.name) == ["One.txt"])
  }

  @Test func emptyFoldersCountAgainstTheCap() throws {
    let shared = try SharedFolder()
    for folder in 0..<20 {
      try FileManager.default.createDirectory(at: shared.folder.appending(component: "Empty \(folder)"), withIntermediateDirectories: true)
    }
    let share = try shared.share()
    share.index.setCap(10)
    for folder in 0..<20 {
      #expect(try share.list(Self.path("Empty \(folder)"), as: Self.everything).isEmpty)
    }
    #expect(share.index.size > 0 && share.index.size <= 10)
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

  @Test func somethingHiddenAfterItsKeptCantBeReached() throws {
    let shared = try SharedFolder()
    let file = try shared.file("Read Me.txt")
    let share = try shared.share()
    #expect(try share.list(Self.path(), as: Self.everything).map(\.name) == ["Read Me.txt"])
    Self.setFinderInfo(of: file, flags: 0x40)
    #expect(throws: HotlineServerShareFailure.notFound) {
      try share.info(of: Array("Read Me.txt".utf8), in: Self.path(), as: Self.everything)
    }
    #expect(throws: HotlineServerShareFailure.notFound) {
      try share.outgoing(Array("Read Me.txt".utf8), in: Self.path(), as: Self.everything)
    }
  }
}
