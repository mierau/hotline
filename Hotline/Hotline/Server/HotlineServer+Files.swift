#if os(macOS)
import Foundation

/// Files: what's in the shared folder, and changes to it, for those allowed. Everything done in
/// the folder is done by `HotlineServerShare`, on the server's threads, off its actor.
extension HotlineServer {
  // MARK: - Sharing

  /// Shares files from `folder`, kept open, or stops for nil. Whether files are shared at all is
  /// still `configuration.files.isOn`. Throws for a folder that can't be opened.
  public func share(folder: URL?) async throws {
    guard let folder else {
      self.share(nil)
      return
    }
    self.share(try await HotlineServerWork.run { try HotlineServerShare(folder: folder) })
  }

  /// Shares a folder already open, as tests do, telling it how much space is free. Downloads and
  /// uploads from one that was shared before, and isn't now, end.
  func share(_ share: HotlineServerShare?) {
    let before = self.sharedFolder?.location
    if self.sharedFolder !== share {
      self.sharedFolder?.stopIndexing()
    }
    self.sharedFolder = share
    if share?.location != before {
      self.dropFileOffers()
    }
    self.indexSharedFolder()
  }

  /// Watches the shared folder, and reads it into its index, while the server's on and shares
  /// files, and not otherwise.
  func indexSharedFolder() {
    if self.status.isRunning, self.configuration.files.isOn {
      self.sharedFolder?.startIndexing()
    } else {
      self.sharedFolder?.stopIndexing()
    }
  }

  /// The shared folder, while files are shared.
  var files: HotlineServerShare? {
    self.configuration.files.isOn ? self.sharedFolder : nil
  }

  /// Who's asking, as the shared folder needs to know: what their account allows, and how they
  /// write names.
  func asker(_ session: Session) -> HotlineServerShare.Asker {
    HotlineServerShare.Asker(access: session.access, encoding: session.textEncoding, isSure: session.encodingShown == .sure, person: session.person)
  }

  // MARK: - Looking

  /// 200: what's in a folder. With nothing shared, it's an empty list, as clients ask for one as
  /// they come in.
  func listFiles(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard let share = self.files else {
      self.reply(to: request, in: id)
      return
    }
    guard let path = HotlineServerShare.Path(field: request.getField(type: .filePath)) else {
      self.replyError(to: request, in: id, Self.saying(.notFound))
      return
    }
    let asker = self.asker(session)
    switch await Self.attempt({ try share.list(path, as: asker) }) {
    case .success(let items):
      self.reply(to: request, in: id) { reply, encoding in
        for item in items {
          reply.setFieldData(type: .fileNameWithInfo, val: item.record(for: encoding))
        }
      }
    case .failure(let failure):
      self.replyError(to: request, in: id, Self.saying(failure))
    }
  }

  /// 206: what's known about a file or folder. Every field the client needs is always there.
  func fileInfo(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id], let (share, name, path) = self.target(of: request, from: id) else {
      return
    }
    let asker = self.asker(session)
    switch await Self.attempt({ try share.info(of: name, in: path, as: asker) }) {
    case .success(let (item, comment)):
      self.reply(to: request, in: id) { reply, encoding in
        reply.setFieldText(type: .fileName, val: item.name, encoding: encoding)
        reply.setFieldText(type: .fileTypeString, val: item.isFolder ? "Folder" : HotlineServerFileTypes.text(item.type), encoding: encoding)
        reply.setFieldText(type: .fileCreatorString, val: item.isFolder ? "n/a" : HotlineServerFileTypes.text(item.creator), encoding: encoding)
        reply.setFieldText(type: .fileComment, val: comment, encoding: encoding)
        reply.setFieldUInt32(type: .fileType, val: item.type)
        reply.setFieldData(type: .fileCreateDate, val: HotlineServerShare.hotlineDate(item.created))
        reply.setFieldData(type: .fileModifyDate, val: HotlineServerShare.hotlineDate(item.modified))
        if !item.isFolder {
          reply.setFieldUInt32(type: .fileSize, val: UInt32(clamping: item.dataSize + item.resourceSize))
        }
      }
    case .failure(let failure):
      self.replyError(to: request, in: id, Self.saying(failure))
    }
  }

  // MARK: - Changing

  /// 207: renames a file or folder, sets its comment, or both. An empty comment, or a single NUL
  /// byte, as classic clients send, clears it.
  func setFileInfo(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id], let (share, name, path) = self.target(of: request, from: id) else {
      return
    }
    let newName = request.getField(type: .fileNewName).flatMap { field -> String? in
      field.data.isEmpty ? nil : self.text(Array(field.data.prefix(1_024)), from: session)
    }
    let comment = request.getField(type: .fileComment).map { field -> String in
      let bytes = Array(field.data.prefix(64 * 1_024))
      return bytes == [0] ? "" : String(self.text(bytes, from: session).prefix(Self.maxCommentLength))
    }
    guard newName != nil || comment != nil else {
      self.reply(to: request, in: id)
      return
    }
    let asker = self.asker(session)
    switch await Self.attempt({ try share.change(name, in: path, newName: newName, comment: comment, as: asker) }) {
    case .success(let changed):
      self.reply(to: request, in: id)
      if changed.from != changed.to {
        self.noteChange(.fileRenamed, changed, by: id)
      }
    case .failure(let failure):
      self.replyError(to: request, in: id, Self.saying(failure))
    }
  }

  /// 204: moves a file or folder to the Trash.
  func deleteFile(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id], let (share, name, path) = self.target(of: request, from: id) else {
      return
    }
    let asker = self.asker(session)
    switch await Self.attempt({ try share.trash(name, in: path, as: asker) }) {
    case .success(let changed):
      self.reply(to: request, in: id)
      self.noteChange(.fileDeleted, changed, by: id)
    case .failure(let failure):
      self.replyError(to: request, in: id, Self.saying(failure))
    }
  }

  /// 205: makes a folder.
  func newFolder(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id] else {
      return
    }
    guard let share = self.files else {
      self.replyError(to: request, in: id, Self.notSharing)
      return
    }
    guard let field = request.getField(type: .fileName), !field.data.isEmpty,
          let path = HotlineServerShare.Path(field: request.getField(type: .filePath)) else {
      self.replyError(to: request, in: id, Self.saying(.badName))
      return
    }
    let name = self.text(Array(field.data.prefix(1_024)), from: session)
    let asker = self.asker(session)
    switch await Self.attempt({ try share.makeFolder(named: name, in: path, as: asker) }) {
    case .success(let changed):
      self.reply(to: request, in: id)
      self.noteChange(.folderMade, changed, by: id)
    case .failure(let failure):
      self.replyError(to: request, in: id, Self.saying(failure))
    }
  }

  /// 208: moves a file or folder to another folder. Without a destination, it's the shared folder.
  func moveFile(_ request: HotlineTransaction, from id: Int) async {
    guard let session = self.sessions[id], let (share, name, path) = self.target(of: request, from: id) else {
      return
    }
    guard let destination = HotlineServerShare.Path(field: request.getField(type: .fileNewPath)) else {
      self.replyError(to: request, in: id, Self.saying(.notFound))
      return
    }
    let asker = self.asker(session)
    switch await Self.attempt({ try share.move(name, in: path, to: destination, as: asker) }) {
    case .success(let changed):
      self.reply(to: request, in: id)
      self.noteChange(.fileMoved, changed, by: id)
    case .failure(let failure):
      self.replyError(to: request, in: id, Self.saying(failure))
    }
  }

  /// 209: aliases aren't made, as they're no use to anyone elsewhere.
  func makeFileAlias(_ request: HotlineTransaction, from id: Int) {
    self.replyError(to: request, in: id, "Aliases can't be made on this server.")
  }

  // MARK: -

  /// The most of a Finder comment that's kept.
  static let maxCommentLength = 1_000

  static let notSharing = "This server isn't sharing files."

  /// What a request names, in the shared folder: its name, and the path to its folder. Nil, with
  /// the reason replied, when nothing's shared, or the request doesn't name anything.
  func target(of request: HotlineTransaction, from id: Int) -> (HotlineServerShare, [UInt8], HotlineServerShare.Path)? {
    guard let share = self.files else {
      self.replyError(to: request, in: id, Self.notSharing)
      return nil
    }
    guard let name = request.getField(type: .fileName)?.data, !name.isEmpty, name.count <= 255,
          let path = HotlineServerShare.Path(field: request.getField(type: .filePath)) else {
      self.replyError(to: request, in: id, Self.saying(.notFound))
      return nil
    }
    return (share, Array(name), path)
  }

  /// Text someone sent, read as they write.
  func text(_ bytes: [UInt8], from session: Session) -> String {
    HotlineServerText.decode(bytes, in: session.textEncoding, isSure: session.encodingShown == .sure)
  }

  /// Notes a change to what's shared in the server's activity, by whoever made it.
  func noteChange(_ kind: HotlineServerActivity.Kind, _ changed: HotlineServerShare.Changed, by id: Int) {
    guard let session = self.sessions[id] else {
      return
    }
    let detail = kind == .fileRenamed || kind == .fileMoved
      ? HotlineServerActivity.detail(changed.from, changed.to)
      : HotlineServerActivity.detail(changed.from)
    self.activity.note(self.entry(kind, about: session, detail: detail))
  }

  /// Runs work in the shared folder off the server's actor, giving back what it made, or why it
  /// couldn't.
  static func attempt<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async -> Result<T, HotlineServerShareFailure> {
    do {
      return .success(try await HotlineServerWork.inFolder(work))
    } catch let failure as HotlineServerShareFailure {
      return .failure(failure)
    } catch {
      return .failure(.couldNot(error.localizedDescription))
    }
  }

  /// What someone's told when something couldn't be done. The system's own reasons, which can say
  /// where on this Mac things are, aren't passed on.
  static func saying(_ failure: HotlineServerShareFailure) -> String {
    switch failure {
    case .notFound:
      "That file or folder can't be found."
    case .dropBox:
      "You can't see inside drop boxes."
    case .notAllowed(let action):
      "You can't \(Self.phrase(action)) on this server."
    case .exists:
      "Something with that name is already there."
    case .badName:
      "That name can't be used."
    case .intoItself:
      "A folder can't be moved into itself."
    case .otherDisk:
      "That can't be moved to another disk."
    case .notForUploads:
      "You can only upload to upload folders and drop boxes."
    case .noRoom:
      "There isn't room for that on this server."
    case .tooBig:
      "That has too much in it to send at once."
    case .busy:
      "That file is already being uploaded."
    case .couldNot:
      "That couldn't be done."
    }
  }

  private static func phrase(_ action: HotlineServerShareFailure.Action) -> String {
    switch action {
    case .renameFiles: "rename files"
    case .renameFolders: "rename folders"
    case .commentFiles: "set file comments"
    case .commentFolders: "set folder comments"
    case .deleteFiles: "delete files"
    case .deleteFolders: "delete folders"
    case .moveFiles: "move files"
    case .moveFolders: "move folders"
    case .makeFolders: "make folders"
    case .downloadFiles: "download files"
    case .downloadFolders: "download folders"
    case .uploadFiles: "upload files"
    case .uploadFolders: "upload folders"
    }
  }
}
#endif
