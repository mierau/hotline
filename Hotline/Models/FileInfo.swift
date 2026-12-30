import SwiftUI
import UniformTypeIdentifiers

@Observable class FileInfo: Identifiable, Hashable {
  let id: UUID
  
  let path: [String]
  let name: String
  
  let type: String
  let creator: String
  let fileSize: UInt
  
  let isFolder: Bool
  let isUnavailable: Bool
  
  var isDropboxFolder: Bool {
    guard self.isFolder else {
      return false
    }

    if self.name.range(of: "upload", options: [.caseInsensitive]) != nil {
      return true
    }

    if self.name.range(of: "dropbox", options: [.caseInsensitive]) != nil {
      return true
    }

    if self.name.range(of: "drop box", options: [.caseInsensitive]) != nil {
      return true
    }

    return false
  }
  
  /// Whether it's a drop box, as servers tell by "drop box" in its name: anyone who can upload can
  /// put files in it, but only accounts with View Drop Boxes can see what's inside, which its red
  /// icon says, as Settings shows your own server's.
  var isDropBox: Bool {
    self.isFolder && self.name.range(of: "drop box", options: [.caseInsensitive]) != nil
  }
  
  var isAppBundle: Bool {
    guard self.isFolder else {
      return false
    }
    return self.name.lowercased().hasSuffix(".app")
  }
  
  var expanded: Bool = false
  var children: [FileInfo]? = nil

  /// Whether this folder's contents were fetched from the server
  /// (as opposed to being a placeholder created by ensureIntermediateFolders).
  var loaded: Bool = false

  /// How many listings of what's in this folder are on their way from the server now, for its row to
  /// show it's being listed while any are.
  var listings = 0

  /// Whether what's in this folder is being listed now.
  var isListing: Bool {
    self.listings > 0
  }

  /// How much is in this folder: as its own listing has it, once it's been listed, which is as up to
  /// date as what's shown in it, or else as the folder it's in has it.
  var folderCount: Int {
    self.loaded ? self.children?.count ?? 0 : Int(self.fileSize)
  }
  
  /// Its extension, or for a file without one, the one its type code goes with.
  private var fileExtension: String {
    let fileExtension = (self.name as NSString).pathExtension.lowercased()
    if fileExtension.isEmpty && !self.type.isEmpty, let ext = FileManager.HFSTypeToExtension[self.type.lowercased()] {
      return ext
    }
    return fileExtension
  }

  /// A server bookmark someone's put up, a Hotline bookmark file, by its type, or, from somewhere
  /// that doesn't keep types, its extension: one to connect to, or keep with your own.
  var isServerBookmark: Bool {
    !self.isFolder && (self.type == "HTbm" || (self.name as NSString).pathExtension.lowercased() == "hlbm")
  }

  /// An upload that hasn't finished, as servers list one, under the name it'll have, or from a
  /// Windows server, with ".hpf" after it: of type 'HTft' and creator 'HTLC', which Hotline has
  /// always called an Incomplete File. It's still on its way to the server, so it can't be
  /// downloaded, looked at, renamed or moved, only looked into and deleted.
  var isIncomplete: Bool {
    !self.isFolder && self.type == "HTft" && self.creator == "HTLC"
  }

  /// What a server bookmark file's for, as a bookmark: its name, without its extension.
  var serverBookmarkName: String {
    (self.name as NSString).pathExtension.lowercased() == "hlbm" ? (self.name as NSString).deletingPathExtension : self.name
  }

  /// An archive that can be previewed by what's in it.
  var archiveKind: ArchiveKind? {
    ArchiveKind(fileExtension: self.fileExtension)
  }

  var isPreviewable: Bool {
    // Not one that's only partly there.
    guard !self.isIncomplete else {
      return false
    }
    let fileExtension = self.fileExtension
    if self.archiveKind != nil {
      return true
    }
    
    if let fileType = UTType(filenameExtension: fileExtension) {
      if fileType.canBePreviewedByQuickLook {
        return true
      }
      
      if fileType.isSubtype(of: .image) {
        return true
      }
      else if fileType.isSubtype(of: .pdf) || fileExtension == "pdf" {
        return true
      }
      else if fileType.isSubtype(of: .audio) {
        return true
      }
      else if fileType.isSubtype(of: .video) {
        return true
      }
      else if fileType.isSubtype(of: .text) {
        return true
      }
    }
    return false
  }
  
  var isImage: Bool {
    let fileExtension = (self.name as NSString).pathExtension
    if let fileType = UTType(filenameExtension: fileExtension) {
      if fileType.isSubtype(of: .image) {
        return true
      }
    }
    return false
  }
  
  /// Only hits have a location label. Keep the components separate for file actions.
  private(set) var searchParent: String?

  init(hotlineFile: HotlineFile, searchResult: Bool = false) {
    if searchResult {
      let parent = hotlineFile.path.dropLast()
      self.searchParent = parent.isEmpty ? "/" : parent.joined(separator: " › ")
    }
    self.id = UUID()
    self.path = hotlineFile.path
    self.name = hotlineFile.name
    self.type = hotlineFile.type
    self.creator = hotlineFile.creator
    self.fileSize = UInt(hotlineFile.fileSize)
    self.isFolder = hotlineFile.isFolder
    // Though one that's only begun coming in is incomplete, with nothing yet.
    let isIncomplete = !hotlineFile.isFolder && hotlineFile.type == "HTft" && hotlineFile.creator == "HTLC"
    self.isUnavailable = (!self.isFolder && (self.fileSize == 0)) && !isIncomplete

    if self.isFolder {
      self.children = []
    }
  }

  /// A file or folder known only from a link to it, as in chat, without its type, creator, or size.
  init(linkedName name: String, path: [String], isFolder: Bool) {
    self.id = UUID()
    self.path = path
    self.name = name
    self.type = ""
    self.creator = ""
    self.fileSize = 0
    self.isFolder = isFolder
    self.isUnavailable = false
    if isFolder {
      self.children = []
    }
  }

  /// Creates a placeholder folder node for building intermediate tree paths.
  init(folderName: String, path: [String]) {
    self.id = UUID()
    self.path = path
    self.name = folderName
    self.type = ""
    self.creator = ""
    self.fileSize = 0
    self.isFolder = true
    self.isUnavailable = false
    self.children = []
  }
  
  static func == (lhs: FileInfo, rhs: FileInfo) -> Bool {
    return lhs.id == rhs.id
  }
  
  func hash(into hasher: inout Hasher) {
    hasher.combine(self.id)
  }
}
