import SwiftUI
import AppKit

/// A server logged in to before, to connect to again in a click.
struct RecentServer: Codable, Hashable, Identifiable {
  var address: String
  var port: Int
  /// The server's own name, or what it was known by, which is its address if nothing else.
  var name: String
  /// When you were last on it: when you logged in to it, or left it. Not known for one remembered
  /// before this was.
  var lastConnected: Date?

  var id: String {
    "\(self.address.lowercased()):\(self.port)"
  }
}

struct HighlightWord: Codable, Hashable {
  var word: String
  var color: String  // "primary", "red", "orange", "yellow", "green", "blue", "purple", "pink"

  static let allColors: [String] = ["primary", "red", "orange", "yellow", "green", "blue", "purple", "pink"]

  /// The color behind the word: the color itself, or in dark mode a tint of it.
  var nsBackgroundColor: NSColor {
    guard let base = self.baseColor else {
      return NSColor(name: nil) { $0.isDark ? NSColor.white.withAlphaComponent(0.22) : .textColor }
    }
    return .highlightBackground(base)
  }

  /// The word's color over it: white or black, or in dark mode a light shade of the color.
  var nsForegroundColor: NSColor {
    guard let base = self.baseColor else {
      return NSColor(name: nil) { $0.isDark ? .white : .textBackgroundColor }
    }
    return .highlightForeground(base, light: self.color == "yellow" ? .black : .white)
  }

  /// The color, as it's shown in light mode. None for "primary", which is the text's own color.
  private var baseColor: NSColor? {
    switch self.color {
    case "red":    return .systemRed
    case "orange": return .systemOrange
    case "yellow": return .systemYellow
    case "green":  return .systemGreen
    case "blue":   return .systemBlue
    case "purple": return .systemPurple
    case "pink":   return NSColor(srgbRed: 1.0, green: 0.34, blue: 0.67, alpha: 1.0)
    default:       return nil
    }
  }

  var swiftUIColor: Color {
    switch self.color {
    case "red":    return .red
    case "orange": return .orange
    case "yellow": return .yellow
    case "green":  return .green
    case "blue":   return .blue
    case "purple": return .purple
    case "pink":   return Color(red: 1.0, green: 0.34, blue: 0.67)
    default:       return Color(white: 0.5)
    }
  }
}

extension NSColor {
  /// A highlight's background: `light`, or the color itself, in light mode, and in dark mode a tint
  /// of the color over what's behind it, since solid colors glare against a dark background.
  static func highlightBackground(_ color: NSColor, light: NSColor? = nil) -> NSColor {
    NSColor(name: nil) { appearance in
      appearance.isDark ? color.withAlphaComponent(0.4) : (light ?? color)
    }
  }

  /// A highlighted word's color: `light` in light mode, and in dark mode a light shade of the
  /// highlight's color, to go with its tint.
  static func highlightForeground(_ color: NSColor, light: NSColor) -> NSColor {
    NSColor(name: nil) { appearance in
      guard appearance.isDark else {
        return light
      }
      var shade = NSColor.white
      appearance.performAsCurrentDrawingAppearance {
        shade = color.usingColorSpace(.sRGB)?.blended(withFraction: 0.6, of: .white) ?? .white
      }
      return shade
    }
  }
}

extension NSAppearance {
  var isDark: Bool {
    self.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
  }
}

extension EnvironmentValues {
  @Entry var preferences: Prefs = Prefs.shared
}

enum PrefsKeys: String {
  case username = "username"
  case userIconID = "user icon id"
  case refusePrivateMessages = "refuse private messages"
  case refusePrivateChat = "refuse private chat"
  case enableAutomaticMessage = "enable automatic message"
  case automaticMessage = "automatic message"
  case playSounds = "play sounds"
  case playChatSound = "play chat sound"
  case playFileTransferCompleteSound = "play file transfer complete sound"
  case playPrivateMessageSound = "play private message sound"
  case playJoinSound = "play join sound"
  case playLeaveSound = "play leave sound"
  case playLoggedInSound = "play logged in sound"
  case playErrorSound = "play error sound"
  case playChatInvitationSound = "play chat invitation sound"
  case showPrivateMessageNotifications = "show private message notifications"
  case showWatchWordNotifications = "show watch word notifications"
  case showTransferNotifications = "show transfer notifications"
  case showMentionNotifications = "show mention notifications"
  case showChatNotifications = "show chat notifications"
  case showPrivateChatNotifications = "show private chat notifications"
  case showBroadcastNotifications = "show broadcast notifications"
  case showBoardPostNotifications = "show board post notifications"
  case showDisconnectNotifications = "show disconnect notifications"
  case showUnreadDockBadge = "show unread dock badge"
  case highlightMentions = "highlight mentions"
  case mentionHighlightColor = "mention highlight color"
  case showBannerToolbar = "show banner toolbar"
  case useServerThemedColors = "use server themed colors"
  case showJoinLeaveMessages = "show join leave messages"
  case showChatIcons = "show chat icons"
  case chatTextSize = "chat text size"
  case playsGIFs = "plays gifs"
  /// Previews on or off, as they were before there was a choice of sites, read only for
  /// `ImagePreviews.saved(in:)`.
  case previewChatImages = "preview chat images"
  case imagePreviews = "image previews"
  case hideOffensiveWords = "hide offensive words"
  case chatHistoryRetention = "chat history retention"
  case downloadFolderBookmark = "download folder bookmark"
  case filesViewMode = "files view mode"
  case filesColumnWidth = "files column width"
  case newsTopicsWidth = "news topics width"
  case boardPostSize = "board post size"
  case newsArticleSize = "news article size"
  case privateMessageSize = "private message size"
  case watchWords = "watch words"
  case recentServers = "recent servers"
  case showRecentServers = "show recent servers"
  case hasCompletedOnboarding = "has completed onboarding"
}

@Observable
class Prefs {
  static let shared = Prefs()
  
  private init() {
    // Private chats went with private messages, until they had their own setting.
    let showPrivateChatNotifications = UserDefaults.standard.object(forKey: PrefsKeys.showPrivateMessageNotifications.rawValue) as? Bool ?? true

    UserDefaults.standard.register(defaults:[
      PrefsKeys.username.rawValue: "unnamed",
      PrefsKeys.userIconID.rawValue: 191,
      PrefsKeys.refusePrivateMessages.rawValue: false,
      PrefsKeys.refusePrivateChat.rawValue: false,
      PrefsKeys.enableAutomaticMessage.rawValue: false,
      PrefsKeys.automaticMessage.rawValue: "",
      PrefsKeys.playSounds.rawValue: true,
      PrefsKeys.playChatSound.rawValue: true,
      PrefsKeys.playFileTransferCompleteSound.rawValue: true,
      PrefsKeys.playPrivateMessageSound.rawValue: true,
      PrefsKeys.playJoinSound.rawValue: true,
      PrefsKeys.playLeaveSound.rawValue: true,
      PrefsKeys.playLoggedInSound.rawValue: true,
      PrefsKeys.playErrorSound.rawValue: true,
      PrefsKeys.playChatInvitationSound.rawValue: true,
      PrefsKeys.showPrivateMessageNotifications.rawValue: true,
      PrefsKeys.showTransferNotifications.rawValue: true,
      PrefsKeys.showWatchWordNotifications.rawValue: true,
      PrefsKeys.showMentionNotifications.rawValue: true,
      PrefsKeys.showChatNotifications.rawValue: false,
      PrefsKeys.showPrivateChatNotifications.rawValue: showPrivateChatNotifications,
      PrefsKeys.showBroadcastNotifications.rawValue: true,
      PrefsKeys.showBoardPostNotifications.rawValue: true,
      PrefsKeys.showDisconnectNotifications.rawValue: true,
      PrefsKeys.showUnreadDockBadge.rawValue: true,
      PrefsKeys.highlightMentions.rawValue: true,
      PrefsKeys.mentionHighlightColor.rawValue: "primary",
      PrefsKeys.showBannerToolbar.rawValue: true,
      PrefsKeys.useServerThemedColors.rawValue: true,
      PrefsKeys.showJoinLeaveMessages.rawValue: true,
      PrefsKeys.showChatIcons.rawValue: true,
      PrefsKeys.chatTextSize.rawValue: ChatTextSize.standard.rawValue,
      PrefsKeys.playsGIFs.rawValue: true,
      PrefsKeys.chatHistoryRetention.rawValue: ChatHistoryRetention.standard.rawValue,
      PrefsKeys.filesViewMode.rawValue: "grid",
      PrefsKeys.filesColumnWidth.rawValue: 230.0,
      PrefsKeys.newsTopicsWidth.rawValue: 200.0,
      PrefsKeys.showRecentServers.rawValue: true,
      PrefsKeys.hasCompletedOnboarding.rawValue: false,
    ])
    
    self.username = UserDefaults.standard.string(forKey: PrefsKeys.username.rawValue)!
    self.userIconID = UserDefaults.standard.integer(forKey: PrefsKeys.userIconID.rawValue)
    self.refusePrivateMessages = UserDefaults.standard.bool(forKey: PrefsKeys.refusePrivateMessages.rawValue)
    self.refusePrivateChat = UserDefaults.standard.bool(forKey: PrefsKeys.refusePrivateChat.rawValue)
    self.enableAutomaticMessage = UserDefaults.standard.bool(forKey: PrefsKeys.enableAutomaticMessage.rawValue)
    self.automaticMessage = UserDefaults.standard.string(forKey: PrefsKeys.automaticMessage.rawValue)!
    self.playSounds = UserDefaults.standard.bool(forKey: PrefsKeys.playSounds.rawValue)
    self.playChatSound = UserDefaults.standard.bool(forKey: PrefsKeys.playChatSound.rawValue)
    self.playFileTransferCompleteSound = UserDefaults.standard.bool(forKey: PrefsKeys.playFileTransferCompleteSound.rawValue)
    self.playPrivateMessageSound = UserDefaults.standard.bool(forKey: PrefsKeys.playPrivateMessageSound.rawValue)
    self.playJoinSound = UserDefaults.standard.bool(forKey: PrefsKeys.playJoinSound.rawValue)
    self.playLeaveSound = UserDefaults.standard.bool(forKey: PrefsKeys.playLeaveSound.rawValue)
    self.playLoggedInSound = UserDefaults.standard.bool(forKey: PrefsKeys.playLoggedInSound.rawValue)
    self.playErrorSound = UserDefaults.standard.bool(forKey: PrefsKeys.playErrorSound.rawValue)
    self.playChatInvitationSound = UserDefaults.standard.bool(forKey: PrefsKeys.playChatInvitationSound.rawValue)
    self.showPrivateMessageNotifications = UserDefaults.standard.bool(forKey: PrefsKeys.showPrivateMessageNotifications.rawValue)
    self.showTransferNotifications = UserDefaults.standard.bool(forKey: PrefsKeys.showTransferNotifications.rawValue)
    self.showWatchWordNotifications = UserDefaults.standard.bool(forKey: PrefsKeys.showWatchWordNotifications.rawValue)
    self.showMentionNotifications = UserDefaults.standard.bool(forKey: PrefsKeys.showMentionNotifications.rawValue)
    self.showChatNotifications = UserDefaults.standard.bool(forKey: PrefsKeys.showChatNotifications.rawValue)
    self.showPrivateChatNotifications = UserDefaults.standard.bool(forKey: PrefsKeys.showPrivateChatNotifications.rawValue)
    self.showBroadcastNotifications = UserDefaults.standard.bool(forKey: PrefsKeys.showBroadcastNotifications.rawValue)
    self.showBoardPostNotifications = UserDefaults.standard.bool(forKey: PrefsKeys.showBoardPostNotifications.rawValue)
    self.showDisconnectNotifications = UserDefaults.standard.bool(forKey: PrefsKeys.showDisconnectNotifications.rawValue)
    self.showUnreadDockBadge = UserDefaults.standard.bool(forKey: PrefsKeys.showUnreadDockBadge.rawValue)
    self.highlightMentions = UserDefaults.standard.bool(forKey: PrefsKeys.highlightMentions.rawValue)
    self.mentionHighlightColor = UserDefaults.standard.string(forKey: PrefsKeys.mentionHighlightColor.rawValue)!
    self.showBannerToolbar = UserDefaults.standard.bool(forKey: PrefsKeys.showBannerToolbar.rawValue)
    self.useServerThemedColors = UserDefaults.standard.bool(forKey: PrefsKeys.useServerThemedColors.rawValue)
    self.showJoinLeaveMessages = UserDefaults.standard.bool(forKey: PrefsKeys.showJoinLeaveMessages.rawValue)
    self.showChatIcons = UserDefaults.standard.bool(forKey: PrefsKeys.showChatIcons.rawValue)
    self.chatTextSize = ChatTextSize.saved()
    self.playsGIFs = UserDefaults.standard.bool(forKey: PrefsKeys.playsGIFs.rawValue)
    self.imagePreviews = ImagePreviews.saved()
    self.hideOffensiveWords = UserDefaults.standard.object(forKey: PrefsKeys.hideOffensiveWords.rawValue) as? Bool
    self.chatHistoryRetention = ChatHistoryRetention.saved
    self.downloadFolderBookmark = UserDefaults.standard.data(forKey: PrefsKeys.downloadFolderBookmark.rawValue)
    self.filesViewMode = UserDefaults.standard.string(forKey: PrefsKeys.filesViewMode.rawValue)!
    self.filesColumnWidth = UserDefaults.standard.double(forKey: PrefsKeys.filesColumnWidth.rawValue)
    self.newsTopicsWidth = UserDefaults.standard.double(forKey: PrefsKeys.newsTopicsWidth.rawValue)
    self.boardPostSize = UserDefaults.standard.string(forKey: PrefsKeys.boardPostSize.rawValue) ?? ""
    self.newsArticleSize = UserDefaults.standard.string(forKey: PrefsKeys.newsArticleSize.rawValue) ?? ""
    self.privateMessageSize = UserDefaults.standard.string(forKey: PrefsKeys.privateMessageSize.rawValue) ?? ""
    self.showRecentServers = UserDefaults.standard.bool(forKey: PrefsKeys.showRecentServers.rawValue)

    self.hasCompletedOnboarding = UserDefaults.standard.bool(forKey: PrefsKeys.hasCompletedOnboarding.rawValue)

    if let recentServersData = UserDefaults.standard.data(forKey: PrefsKeys.recentServers.rawValue),
       let decoded = try? JSONDecoder().decode([RecentServer].self, from: recentServersData) {
      self.recentServers = decoded
    } else {
      self.recentServers = []
    }

    if let watchWordsData = UserDefaults.standard.data(forKey: PrefsKeys.watchWords.rawValue) {
      if let decoded = try? JSONDecoder().decode([HighlightWord].self, from: watchWordsData) {
        self.watchWords = decoded
      } else if let legacy = try? JSONDecoder().decode([String].self, from: watchWordsData) {
        self.watchWords = legacy.map { HighlightWord(word: $0, color: "primary") }
      } else {
        self.watchWords = []
      }
    } else {
      self.watchWords = []
    }

    self.openDownloadFolder()
  }

  var username: String {
    didSet { UserDefaults.standard.set(self.username, forKey: PrefsKeys.username.rawValue) }
  }
  
  var userIconID: Int {
    didSet { UserDefaults.standard.set(self.userIconID, forKey: PrefsKeys.userIconID.rawValue) }
  }
  
  var refusePrivateMessages: Bool {
    didSet { UserDefaults.standard.set(self.refusePrivateMessages, forKey: PrefsKeys.refusePrivateMessages.rawValue) }
  }
  
  var playSounds: Bool {
    didSet { UserDefaults.standard.set(self.playSounds, forKey: PrefsKeys.playSounds.rawValue) }
  }
  
  var playChatSound: Bool {
    didSet { UserDefaults.standard.set(self.playChatSound, forKey: PrefsKeys.playChatSound.rawValue) }
  }
  
  var playFileTransferCompleteSound: Bool {
    didSet { UserDefaults.standard.set(self.playFileTransferCompleteSound, forKey: PrefsKeys.playFileTransferCompleteSound.rawValue) }
  }
  
  var playPrivateMessageSound: Bool {
    didSet { UserDefaults.standard.set(self.playPrivateMessageSound, forKey: PrefsKeys.playPrivateMessageSound.rawValue) }
  }
  
  var playJoinSound: Bool {
    didSet { UserDefaults.standard.set(self.playJoinSound, forKey: PrefsKeys.playJoinSound.rawValue) }
  }
  
  var playLeaveSound: Bool {
    didSet { UserDefaults.standard.set(self.playLeaveSound, forKey: PrefsKeys.playLeaveSound.rawValue) }
  }
  
  var playLoggedInSound: Bool {
    didSet { UserDefaults.standard.set(self.playLoggedInSound, forKey: PrefsKeys.playLoggedInSound.rawValue) }
  }
  
  var playErrorSound: Bool {
    didSet { UserDefaults.standard.set(self.playErrorSound, forKey: PrefsKeys.playErrorSound.rawValue) }
  }
  
  var playChatInvitationSound: Bool {
    didSet { UserDefaults.standard.set(self.playChatInvitationSound, forKey: PrefsKeys.playChatInvitationSound.rawValue) }
  }
  
  var refusePrivateChat: Bool {
    didSet { UserDefaults.standard.set(self.refusePrivateChat, forKey: PrefsKeys.refusePrivateChat.rawValue) }
  }
  
  var enableAutomaticMessage: Bool {
    didSet { UserDefaults.standard.set(self.enableAutomaticMessage, forKey: PrefsKeys.enableAutomaticMessage.rawValue) }
  }
  
  var automaticMessage: String {
    didSet { UserDefaults.standard.set(self.automaticMessage, forKey: PrefsKeys.automaticMessage.rawValue) }
  }
  
  var showPrivateMessageNotifications: Bool {
    didSet { UserDefaults.standard.set(self.showPrivateMessageNotifications, forKey: PrefsKeys.showPrivateMessageNotifications.rawValue) }
  }

  var showTransferNotifications: Bool {
    didSet { UserDefaults.standard.set(self.showTransferNotifications, forKey: PrefsKeys.showTransferNotifications.rawValue) }
  }

  var showWatchWordNotifications: Bool {
    didSet { UserDefaults.standard.set(self.showWatchWordNotifications, forKey: PrefsKeys.showWatchWordNotifications.rawValue) }
  }

  var showMentionNotifications: Bool {
    didSet { UserDefaults.standard.set(self.showMentionNotifications, forKey: PrefsKeys.showMentionNotifications.rawValue) }
  }

  /// For every message in a server's chat, not just the ones that mention you.
  var showChatNotifications: Bool {
    didSet { UserDefaults.standard.set(self.showChatNotifications, forKey: PrefsKeys.showChatNotifications.rawValue) }
  }

  /// For invitations to private chats, and messages in the ones you're in.
  var showPrivateChatNotifications: Bool {
    didSet { UserDefaults.standard.set(self.showPrivateChatNotifications, forKey: PrefsKeys.showPrivateChatNotifications.rawValue) }
  }

  /// For what a server, or its administrators, send everyone.
  var showBroadcastNotifications: Bool {
    didSet { UserDefaults.standard.set(self.showBroadcastNotifications, forKey: PrefsKeys.showBroadcastNotifications.rawValue) }
  }

  /// For new posts on a server's message board.
  var showBoardPostNotifications: Bool {
    didSet { UserDefaults.standard.set(self.showBoardPostNotifications, forKey: PrefsKeys.showBoardPostNotifications.rawValue) }
  }

  /// For being disconnected by an administrator, with what they said.
  var showDisconnectNotifications: Bool {
    didSet { UserDefaults.standard.set(self.showDisconnectNotifications, forKey: PrefsKeys.showDisconnectNotifications.rawValue) }
  }

  /// Whether the Dock icon shows what the unread counts in every server window's sidebar add up to.
  var showUnreadDockBadge: Bool {
    didSet { UserDefaults.standard.set(self.showUnreadDockBadge, forKey: PrefsKeys.showUnreadDockBadge.rawValue) }
  }

  var highlightMentions: Bool {
    didSet { UserDefaults.standard.set(self.highlightMentions, forKey: PrefsKeys.highlightMentions.rawValue) }
  }

  var mentionHighlightColor: String {
    didSet { UserDefaults.standard.set(self.mentionHighlightColor, forKey: PrefsKeys.mentionHighlightColor.rawValue) }
  }

  var showBannerToolbar: Bool {
    didSet { UserDefaults.standard.set(self.showBannerToolbar, forKey: PrefsKeys.showBannerToolbar.rawValue) }
  }

  /// Server windows in the colors of each server's banner.
  var useServerThemedColors: Bool {
    didSet { UserDefaults.standard.set(self.useServerThemedColors, forKey: PrefsKeys.useServerThemedColors.rawValue) }
  }

  /// Servers you've been on lately, under the address in a new server window.
  var showRecentServers: Bool {
    didSet { UserDefaults.standard.set(self.showRecentServers, forKey: PrefsKeys.showRecentServers.rawValue) }
  }
  
  var showJoinLeaveMessages: Bool {
    didSet { UserDefaults.standard.set(self.showJoinLeaveMessages, forKey: PrefsKeys.showJoinLeaveMessages.rawValue) }
  }

  var showChatIcons: Bool {
    didSet { UserDefaults.standard.set(self.showChatIcons, forKey: PrefsKeys.showChatIcons.rawValue) }
  }

  var chatTextSize: ChatTextSize {
    didSet { UserDefaults.standard.set(self.chatTextSize.rawValue, forKey: PrefsKeys.chatTextSize.rawValue) }
  }

  /// Whether GIFs, and other animated pictures, play by themselves in previews, unless the system's
  /// Animated Images setting is off, or only while the pointer's over them.
  var playsGIFs: Bool {
    didSet {
      UserDefaults.standard.set(self.playsGIFs, forKey: PrefsKeys.playsGIFs.rawValue)
      NotificationCenter.default.post(name: Prefs.playsGIFsDidChange, object: nil)
    }
  }

  /// Posted as `playsGIFs` changes, for previews, which aren't SwiftUI's, to start or stop.
  static let playsGIFsDidChange = Notification.Name("Hotline.playsGIFsDidChange")

  /// Which links to pictures show the picture by itself. See `ImagePreviews`.
  var imagePreviews: ImagePreviews {
    didSet { UserDefaults.standard.set(self.imagePreviews.rawValue, forKey: PrefsKeys.imagePreviews.rawValue) }
  }

  /// Whether swearing and slurs are hidden where others' words show, once it's been chosen. Until
  /// then, nil, and they're hidden on a child's Mac, as `HiddenWords.isOn` has it.
  var hideOffensiveWords: Bool? {
    didSet { UserDefaults.standard.set(self.hideOffensiveWords, forKey: PrefsKeys.hideOffensiveWords.rawValue) }
  }

  /// How long chat, and private messages, are kept on this Mac, for when you're back.
  var chatHistoryRetention: ChatHistoryRetention {
    didSet { UserDefaults.standard.set(self.chatHistoryRetention.rawValue, forKey: PrefsKeys.chatHistoryRetention.rawValue) }
  }

  var filesViewMode: String {
    didSet { UserDefaults.standard.set(self.filesViewMode, forKey: PrefsKeys.filesViewMode.rawValue) }
  }

  /// How wide the files' columns are, as they were last made all at once, by dragging the line after
  /// one with ⌥.
  var filesColumnWidth: Double {
    didSet { UserDefaults.standard.set(self.filesColumnWidth, forKey: PrefsKeys.filesColumnWidth.rawValue) }
  }

  /// How wide the news's topics are, beside its articles, as they were last dragged to.
  var newsTopicsWidth: Double {
    didSet { UserDefaults.standard.set(self.newsTopicsWidth, forKey: PrefsKeys.newsTopicsWidth.rawValue) }
  }

  /// How big the new post sheet was last made, to open it as big again, or nothing, for as big as
  /// it opens on its own.
  var boardPostSize: String {
    didSet { UserDefaults.standard.set(self.boardPostSize, forKey: PrefsKeys.boardPostSize.rawValue) }
  }

  /// How big the new article sheet was last made, as for the board's.
  var newsArticleSize: String {
    didSet { UserDefaults.standard.set(self.newsArticleSize, forKey: PrefsKeys.newsArticleSize.rawValue) }
  }

  /// How big the private message sheet was last made, as for the board's.
  var privateMessageSize: String {
    didSet { UserDefaults.standard.set(self.privateMessageSize, forKey: PrefsKeys.privateMessageSize.rawValue) }
  }

  var watchWords: [HighlightWord] {
    didSet {
      if let encoded = try? JSONEncoder().encode(self.watchWords) {
        UserDefaults.standard.set(encoded, forKey: PrefsKeys.watchWords.rawValue)
      }
    }
  }

  /// Servers logged in to, the latest first.
  var recentServers: [RecentServer] {
    didSet {
      if let encoded = try? JSONEncoder().encode(self.recentServers) {
        UserDefaults.standard.set(encoded, forKey: PrefsKeys.recentServers.rawValue)
      }
    }
  }

  /// Puts a server first among the recent ones, once, as just connected to, with the name it goes
  /// by now, or if that isn't given, the name it had, keeping the last dozen.
  func rememberServer(address: String, port: Int, name: String? = nil) {
    var server = RecentServer(address: address, port: port, name: address, lastConnected: .now)
    let known = self.recentServers.first { $0.id == server.id }
    if let name, !name.isBlank {
      server.name = name
    }
    else if let known {
      server.name = known.name
    }
    var servers = self.recentServers.filter { $0.id != server.id }
    servers.insert(server, at: 0)
    self.recentServers = Array(servers.prefix(12))
  }

  var hasCompletedOnboarding: Bool {
    didSet { UserDefaults.standard.set(self.hasCompletedOnboarding, forKey: PrefsKeys.hasCompletedOnboarding.rawValue) }
  }

  var downloadFolderBookmark: Data? {
    didSet {
      UserDefaults.standard.set(self.downloadFolderBookmark, forKey: PrefsKeys.downloadFolderBookmark.rawValue)
      self.openDownloadFolder()
    }
  }

  /// The folder downloads go to, as its bookmark has it, and whether it was opened for Hotline to
  /// use, which it has to be closed again after: once, when it's chosen or Hotline starts, and
  /// closed when another is, rather than each time it's used, which macOS takes only so many of.
  @ObservationIgnored private var downloadFolder: (url: URL, isOpen: Bool)?

  /// Opens the chosen folder, closing the one that was open, and renews its bookmark for a folder
  /// that's been moved. One that can't be found now, like one on a drive that isn't connected, stays
  /// chosen, with downloads going to Downloads until it's back.
  private func openDownloadFolder() {
    if let folder = self.downloadFolder, folder.isOpen {
      folder.url.stopAccessingSecurityScopedResource()
    }
    self.downloadFolder = nil

    var isStale = false
    guard let bookmark = self.downloadFolderBookmark,
          let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) else {
      return
    }
    self.downloadFolder = (url, url.startAccessingSecurityScopedResource())

    // Renewed once it's open, which opens it again, by the renewed one.
    if isStale, let renewed = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
      self.downloadFolderBookmark = renewed
    }
  }

  /// Where downloads go: the chosen folder, while it's there, or Downloads.
  var resolvedDownloadFolder: URL {
    guard let url = self.downloadFolder?.url, FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
      return .downloadsDirectory
    }
    return url
  }

  var downloadFolderDisplay: String? {
    guard self.downloadFolderBookmark != nil else { return nil }
    let url = self.resolvedDownloadFolder
    if url == .downloadsDirectory { return nil }
    return url.lastPathComponent
  }

}

enum ChatTextSize: String, CaseIterable, Identifiable, Sendable {
  case small, standard, large, larger, largest

  static func saved(in defaults: UserDefaults = .standard) -> ChatTextSize {
    defaults.string(forKey: PrefsKeys.chatTextSize.rawValue).flatMap(ChatTextSize.init(rawValue:)) ?? .standard
  }

  var id: String { self.rawValue }
  var title: String { self.rawValue.capitalized }

  var pointSize: CGFloat {
    switch self {
    case .small: NSFont.systemFontSize - 2
    case .standard: NSFont.systemFontSize
    case .large: NSFont.systemFontSize + 2
    case .larger: NSFont.systemFontSize + 4
    case .largest: NSFont.systemFontSize + 6
    }
  }

  var font: NSFont {
    NSFont.systemFont(ofSize: self.pointSize)
  }
}

/// How long chat, and private messages, are kept on this Mac, for when you're back on a server.
enum ChatHistoryRetention: String, CaseIterable, Identifiable, Sendable {
  case never
  case day
  case week
  case month
  case year
  case forever

  static let standard = ChatHistoryRetention.year

  /// As it's set, which can be read from anywhere.
  static var saved: ChatHistoryRetention {
    UserDefaults.standard.string(forKey: PrefsKeys.chatHistoryRetention.rawValue).flatMap(ChatHistoryRetention.init(rawValue:)) ?? .standard
  }

  var id: String {
    self.rawValue
  }

  var title: String {
    switch self {
    case .never: "Never"
    case .day: "1 Day"
    case .week: "1 Week"
    case .month: "1 Month"
    case .year: "1 Year"
    case .forever: "Forever"
    }
  }

  /// How long, in a sentence: chat older than a week.
  var phrase: String {
    switch self {
    case .never: "now"
    case .day: "a day"
    case .week: "a week"
    case .month: "a month"
    case .year: "a year"
    case .forever: "ever"
    }
  }

  /// The oldest chat that's kept, as of `now`, or nil when it's all kept.
  func cutoff(from now: Date) -> Date? {
    let calendar = Calendar.current
    switch self {
    case .never: return now
    case .day: return calendar.date(byAdding: .day, value: -1, to: now)
    case .week: return calendar.date(byAdding: .day, value: -7, to: now)
    case .month: return calendar.date(byAdding: .month, value: -1, to: now)
    case .year: return calendar.date(byAdding: .year, value: -1, to: now)
    case .forever: return nil
    }
  }

  /// Whether changing to `other` deletes chat this keeps.
  func keepsMore(than other: ChatHistoryRetention) -> Bool {
    let order = Self.allCases
    return order.firstIndex(of: self)! > order.firstIndex(of: other)!
  }
}

/// Which links to pictures show the picture by itself, in chat, on the board, and in the news and
/// private messages: none, those from where it's safe to, or any, which lets the site a picture's
/// on see your IP address. See `ImagePreview.Sources`.
enum ImagePreviews: String, CaseIterable, Identifiable, Sendable {
  case never
  case trustedSites
  case anySite

  static let standard = ImagePreviews.trustedSites

  /// As it's set, or as previews were, on or off, before there was a choice of sites.
  static func saved(in defaults: UserDefaults = .standard) -> ImagePreviews {
    if let saved = defaults.string(forKey: PrefsKeys.imagePreviews.rawValue).flatMap(ImagePreviews.init(rawValue:)) {
      return saved
    }
    return defaults.object(forKey: PrefsKeys.previewChatImages.rawValue) as? Bool == false ? .never : .standard
  }

  var id: String {
    self.rawValue
  }

  var title: String {
    switch self {
    case .never: "Never"
    case .trustedSites: "From Trusted Sites"
    case .anySite: "From Any Site"
    }
  }

  /// What it means, in a line under it in the settings, when that needs saying.
  var explanation: String? {
    switch self {
    case .never: nil
    case .trustedSites: "Popular image hosts and the server you're on."
    case .anySite: "Those sites can see your IP address, as if you'd visited them."
    }
  }
}
