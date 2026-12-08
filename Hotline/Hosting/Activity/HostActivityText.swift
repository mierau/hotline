#if os(macOS)
import Foundation

/// A line of activity as the Activity window shows it: a symbol, what happened, and a little more.
struct HostActivityLine: Equatable {
  enum Tone: Equatable {
    case plain
    /// Something to look into, like connections turned away.
    case warning
    /// Someone kept out.
    case serious
    case good
  }

  var symbol: String
  var tone: Tone = .plain
  var title: String
  var subtitle: String?
  /// Whether `title` is what someone said, shown as they said it.
  var isQuote = false
}

/// How the Activity window words what happened, for the whole server, where it says who, or for
/// one person, where it's about them, or what they did to someone else.
enum HostActivityText {
  /// What `entry` says, shown in the activity of `shown`, or everyone's for nil.
  static func line(for entry: HotlineServerActivity, shownFor shown: HotlineServerVisitor.ID?) -> HostActivityLine {
    let everyone = shown == nil
    // Something they did to someone else, shown among what they did.
    let byThem = shown != nil && entry.actor == shown && entry.visitor != shown
    let subject = self.subject(of: entry)
    let actor = self.actor(of: entry)
    let count = entry.count

    switch entry.kind {
    case .started:
      return HostActivityLine(symbol: "power", tone: .good, title: "Your server started")
    case .stopped:
      return HostActivityLine(symbol: "power", title: "Your server stopped")

    case .visit:
      var title = "Connected"
      if let ended = entry.ended, ended.timeIntervalSince(entry.started) >= 60 {
        title = "Connected for \(self.duration(from: entry.started, to: ended))"
      }
      var details: [String] = []
      if !everyone, let name = entry.name {
        details.append("As “\(name)”")
      }
      if let version = entry.clientVersion, let app = self.app(version) {
        details.append(app)
      }
      if entry.isSecure == true {
        details.append("secure")
      }
      let subtitle = details.isEmpty ? nil : self.capitalized(details.joined(separator: ", "))
      return HostActivityLine(symbol: "arrow.right.circle", title: everyone ? "\(subject) \(self.lowercasedFirst(title))" : title, subtitle: subtitle)

    case .turnedAway:
      let reason = entry.isFromManyPlaces ? "From many places" : self.reason(entry.reason)
      let times = count == 1 ? "Turned away" : "Turned away \(count.formatted()) times"
      let title = everyone && !entry.isFromManyPlaces ? "\(subject) was \(self.lowercasedFirst(times))" : times
      // Something that isn't a Hotline app is most likely a scan, which is nothing to worry about.
      let tone: HostActivityLine.Tone = entry.reason == .notHotline ? .plain : .warning
      return HostActivityLine(symbol: "hand.raised", tone: tone, title: title, subtitle: self.joined(reason, self.span(entry)))

    case .busy:
      let title = count == 1 ? "Turned away a connection" : "Turned away \(count.formatted()) connections"
      return HostActivityLine(symbol: "exclamationmark.triangle", tone: .warning, title: title, subtitle: self.joined(self.reason(entry.reason), self.span(entry)))

    case .failedLogin:
      let many = entry.isFromManyPlaces
      let tried = many ? "" : " as “\(entry.detail ?? "")”"
      let times = count == 1 ? "Failed to log in\(tried)" : "Failed to log in \(count.formatted()) times\(tried)"
      let title = everyone && !many ? "\(subject) \(self.lowercasedFirst(times))" : times
      return HostActivityLine(symbol: "key", tone: .warning, title: title, subtitle: many ? self.joined("From many places", self.span(entry)) : self.span(entry))

    case .renamed:
      let name = entry.name ?? ""
      let changed = count == 1 ? "Changed name to “\(name)”" : "Changed name \(count.formatted()) times, to “\(name)”"
      let was = entry.detail.map { "Was “\($0)”" }
      return HostActivityLine(symbol: "pencil", title: everyone ? "\(entry.detail ?? subject) \(self.lowercasedFirst(changed))" : changed, subtitle: everyone ? nil : was)

    case .chat:
      return HostActivityLine(symbol: "text.bubble", title: entry.detail ?? "", subtitle: everyone ? "\(subject), in the chat" : "In the chat", isQuote: true)
    case .emote:
      return HostActivityLine(symbol: "text.bubble", title: "\(entry.name ?? subject) \(entry.detail ?? "")", subtitle: "In the chat")

    case .privateMessages:
      let sent = count == 1 ? "Sent a private message" : "Sent \(count.formatted()) private messages"
      return HostActivityLine(symbol: "bubble.left.and.bubble.right", title: everyone ? "\(subject) \(self.lowercasedFirst(sent))" : sent, subtitle: self.span(entry))
    case .invitations:
      let sent = count == 1 ? "Invited someone to a private chat" : "Sent \(count.formatted()) invitations to private chats"
      return HostActivityLine(symbol: "person.badge.plus", title: everyone ? "\(subject) \(self.lowercasedFirst(sent))" : sent, subtitle: self.span(entry))
    case .broadcast:
      // The host's own, from the app, have no name, and are theirs.
      let by = entry.visitor == HotlineServerVisitor.host && entry.name == nil ? "you" : subject
      return HostActivityLine(symbol: "megaphone", title: entry.detail ?? "", subtitle: everyone ? "Sent to everyone by \(by)" : "Sent to everyone", isQuote: true)
    case .slowedDown:
      let slowed = "Slowed down for sending too much, too fast"
      let times = count == 1 ? nil : "\(count.formatted()) times"
      return HostActivityLine(symbol: "tortoise", tone: .warning, title: everyone ? "\(subject) was \(self.lowercasedFirst(slowed))" : slowed, subtitle: self.joined(times, self.span(entry)))

    case .disconnected:
      guard let actor else {
        let why = switch entry.reason {
        case .accountDeleted: "as their account was deleted"
        case .flooding: "as they kept sending too much, too fast"
        default: "as they'd stopped reading what was sent"
        }
        return HostActivityLine(symbol: "xmark.circle", title: everyone ? "\(subject) was disconnected" : "Disconnected", subtitle: self.capitalized(why))
      }
      return self.moderation("xmark.circle", .plain, done: "disconnected", by: actor, to: subject, everyone: everyone, byThem: byThem)
    case .bannedForNow where entry.reason == .flooding:
      // By the server itself, for a while.
      let kept = "Disconnected and kept out for \(HotlineServer.temporaryBan.components.seconds / 60) minutes"
      return HostActivityLine(symbol: "nosign", tone: .serious, title: everyone ? "\(subject) was \(self.lowercasedFirst(kept))" : kept, subtitle: "As they kept sending too much, too fast")
    case .bannedForNow:
      return self.moderation("nosign", .serious, done: "banned", until: "until the server stops", by: actor ?? "you", to: subject, everyone: everyone, byThem: byThem)
    case .bannedForGood:
      return self.moderation("nosign", .serious, done: "banned", until: "for good", by: actor ?? "you", to: subject, everyone: everyone, byThem: byThem)
    case .bannedForAWhile:
      // For an hour, a day or a week, as the host chose.
      let length = entry.detail.flatMap(Double.init).map {
        "for " + Duration.seconds($0).formatted(.units(allowed: [.weeks, .days, .hours, .minutes], width: .wide, maximumUnitCount: 1))
      } ?? "for a while"
      return self.moderation("nosign", .serious, done: "banned", until: length, by: actor ?? "you", to: subject, everyone: everyone, byThem: byThem)
    case .unbanned:
      let line = byThem ? "Let \(subject) back in" : everyone ? "\(self.capitalized(actor ?? "you")) let \(subject) back in" : "Let back in by \(actor ?? "you")"
      return HostActivityLine(symbol: "checkmark.circle", title: line)

    case .accountCreated, .accountChanged, .accountDeleted:
      let login = entry.detail ?? entry.login ?? ""
      let (symbol, done) = switch entry.kind {
      case .accountCreated:
        ("person.crop.circle.badge.plus", "made")
      case .accountDeleted:
        ("person.crop.circle.badge.minus", "deleted")
      default:
        ("person.crop.circle", "changed")
      }
      let by = actor ?? "you"
      let title = byThem ? "\(self.capitalized(done)) the account “\(login)”"
        : everyone ? "\(self.capitalized(by)) \(done) the account “\(login)”"
        : "Account \(done) by \(by)"
      return HostActivityLine(symbol: symbol, title: title)

    case .downloaded, .uploaded:
      let transfer = entry.transfer ?? HotlineServerActivity.Transfer(path: "", size: 0, status: .finished)
      let line = self.transferLine(transfer, isUpload: entry.kind == .uploaded, ended: entry.ended != nil, byYou: entry.actor == HotlineServerVisitor.host)
      // "Downloading" on its own, and "Ada is downloading" for everyone.
      let doing = line.isGoing ? "is " : ""
      return HostActivityLine(
        symbol: line.symbol,
        tone: line.tone,
        title: everyone ? "\(subject) \(doing)\(self.lowercasedFirst(line.title))" : line.title,
        subtitle: self.joined(line.outcome, self.itemFolder(transfer.path), line.amount)
      )

    case .transferRefused:
      guard let refused = entry.refusedTransfer else {
        let refused = "Refused \(count.formatted()) downloads and uploads"
        return HostActivityLine(symbol: "nosign", tone: .warning, title: refused, subtitle: self.joined("From many places", self.span(entry)))
      }
      let name = self.itemName(refused.path)
      let what = name.isEmpty ? "something" : refused.isFolder ? "the folder “\(name)”" : "“\(name)”"
      let tried = count == 1 ? "" : " \(count.formatted()) times"
      let line = "Couldn't \(refused.isUpload ? "upload" : "download") \(what)\(tried)"
      return HostActivityLine(
        symbol: "nosign",
        tone: .warning,
        title: everyone ? "\(subject) \(self.lowercasedFirst(line))" : line,
        // What they were told, without its last full stop, as it's one part of a line of them.
        subtitle: self.joined(refused.reason.hasSuffix(".") ? String(refused.reason.dropLast()) : refused.reason, self.span(entry))
      )

    case .boardPost:
      // The host's own, from Settings, go under the server's name, and are theirs.
      let by = entry.visitor == HotlineServerVisitor.host ? "You" : subject
      return HostActivityLine(symbol: "note.text", title: entry.detail ?? "", subtitle: everyone ? "\(by), on the message board" : "On the message board", isQuote: true)
    case .boardPostEdited:
      let parts = entry.parts
      let whose = parts.first.map { $0.isEmpty ? "a post" : "\($0)’s post" } ?? "a post"
      let line = "Edited \(whose) on the message board"
      let says = parts.count > 1 ? self.firstLine(of: parts[1]) : nil
      return HostActivityLine(symbol: "pencil", title: everyone ? "You \(self.lowercasedFirst(line))" : line, subtitle: says.map { "“\($0)”" })
    case .boardPostHidden, .boardPostShown:
      let parts = entry.parts
      let whose = parts.first.map { $0.isEmpty ? "a post" : "\($0)’s post" } ?? "a post"
      let line = entry.kind == .boardPostHidden ? "Hid \(whose) on the message board" : "Showed \(whose) on the message board again"
      let says = parts.count > 1 ? self.firstLine(of: parts[1]) : nil
      return HostActivityLine(symbol: entry.kind == .boardPostHidden ? "eye.slash" : "eye", title: everyone ? "You \(self.lowercasedFirst(line))" : line, subtitle: says.map { "“\($0)”" })
    case .boardPostDeleted:
      let parts = entry.parts
      let whose = parts.first.map { $0.isEmpty ? "a post" : "\($0)’s post" } ?? "a post"
      let line = "Deleted \(whose) from the message board"
      let said = parts.count > 1 ? self.firstLine(of: parts[1]) : nil
      return HostActivityLine(symbol: "trash", title: everyone ? "You \(self.lowercasedFirst(line))" : line, subtitle: said.map { "“\($0)”" })
    case .boardCleared:
      let line = "Cleared the message board"
      let posts = count == 1 ? "1 post taken off" : "\(count.formatted()) posts taken off"
      return HostActivityLine(symbol: "trash", title: everyone ? "You \(self.lowercasedFirst(line))" : line, subtitle: posts)

    case .articlePosted, .articleDeleted:
      let parts = entry.parts
      let title = parts.count > 1 ? parts[1] : ""
      let line = entry.kind == .articlePosted ? "Posted “\(title)” to News" : "Deleted the article “\(title)”"
      let replies = entry.kind == .articleDeleted && parts.count > 2 && parts[2] == "replies" ? "with its replies" : nil
      return HostActivityLine(
        symbol: entry.kind == .articlePosted ? "newspaper" : "trash",
        title: everyone ? "\(self.newsDoer(of: entry, subject)) \(self.lowercasedFirst(line))" : line,
        subtitle: self.joined(self.newsPlace(parts.first ?? ""), replies)
      )
    case .newsItemMade, .newsItemDeleted:
      let parts = entry.parts
      let path = parts.first ?? ""
      let what = parts.count > 1 && parts[1] == "category" ? "category" : "topic"
      let name = path.split(separator: "/").last.map(String.init) ?? path
      let line = entry.kind == .newsItemMade ? "Made the \(what) “\(name)”" : "Deleted the \(what) “\(name)”"
      let inside = path.split(separator: "/").dropLast().joined(separator: "/")
      return HostActivityLine(
        symbol: entry.kind == .newsItemMade ? (what == "category" ? "folder.badge.plus" : "newspaper") : "trash",
        title: everyone ? "\(self.newsDoer(of: entry, subject)) \(self.lowercasedFirst(line))" : line,
        subtitle: self.joined(inside.isEmpty ? "In News" : "In “\(inside)”", entry.kind == .newsItemDeleted ? "with everything in it" : nil)
      )
    case .newsItemRenamed, .newsItemMoved:
      // The path before, then the new name, or where it went, then which it is.
      let parts = entry.parts
      let path = parts.first ?? ""
      let name = path.split(separator: "/").last.map(String.init) ?? path
      let inside = path.split(separator: "/").dropLast().joined(separator: "/")
      let what = parts.count > 2 && parts[2] == "category" ? "category" : "topic"
      let to = parts.count > 1 ? parts[1] : ""
      let (symbol, line, subtitle) = entry.kind == .newsItemRenamed
        ? ("pencil", "Renamed the \(what) “\(name)” to “\(to)”", inside.isEmpty ? "In News" : "In “\(inside)”")
        : ("folder", "Moved the \(what) “\(name)” " + (to.isEmpty ? "to the top of News" : "into “\(to)”"), inside.isEmpty ? "From the top of News" : "From “\(inside)”")
      return HostActivityLine(symbol: symbol, title: everyone ? "\(self.newsDoer(of: entry, subject)) \(self.lowercasedFirst(line))" : line, subtitle: subtitle)
    case .newsFeedImported:
      let parts = entry.parts
      let articles = count == 1 ? "1 article" : "\(count.formatted()) articles"
      let source = parts.count > 1 && !parts[1].isEmpty ? parts[1] : "its feed"
      return HostActivityLine(symbol: "dot.radiowaves.up.forward", title: "Added \(articles) from \(source)", subtitle: self.newsPlace(parts.first ?? ""))

    case .fileDeleted, .fileRenamed, .fileMoved, .folderMade:
      let parts = entry.parts
      let from = parts.first ?? ""
      let to = parts.count > 1 ? parts[1] : from
      let (symbol, line): (String, String) = switch entry.kind {
      case .fileDeleted:
        ("trash", "Moved “\(self.itemName(from))” to the Trash")
      case .fileRenamed:
        ("pencil", "Renamed “\(self.itemName(from))” to “\(self.itemName(to))”")
      case .fileMoved:
        ("folder", "Moved “\(self.itemName(from))” \(self.lowercasedFirst(self.itemFolder(to)))")
      default:
        ("folder.badge.plus", "Made the folder “\(self.itemName(from))”")
      }
      return HostActivityLine(
        symbol: symbol,
        title: everyone ? "\(subject) \(self.lowercasedFirst(line))" : line,
        subtitle: entry.kind == .fileMoved ? nil : self.itemFolder(from)
      )
    }
  }

  /// A download or upload, as its line says it: what they did, as far as it went, as its title,
  /// and how it ended, unless it finished, and how much went, for under it.
  private static func transferLine(_ transfer: HotlineServerActivity.Transfer, isUpload: Bool, ended: Bool, byYou: Bool) -> (symbol: String, tone: HostActivityLine.Tone, title: String, isGoing: Bool, outcome: String?, amount: String?) {
    let name = self.itemName(transfer.path)
    let what = transfer.isFolder ? "the folder “\(name)”" : "“\(name)”"
    let symbol = transfer.isPreview ? "eye" : isUpload ? "arrow.up.circle" : "arrow.down.circle"
    // As a verb: download, upload or preview, and how it's said as it goes, and once it's done.
    let (verb, going, done) = transfer.isPreview ? ("preview", "Previewing", "Previewed")
      : isUpload ? ("upload", "Uploading", "Uploaded")
      : ("download", "Downloading", "Downloaded")
    let size = transfer.size.formatted(.byteCount(style: .file))
    let sofar = "\(transfer.done.formatted(.byteCount(style: .file))) of \(size)"

    // Still going on.
    if !ended, transfer.status.isOngoing {
      let isGoing = transfer.status == .going
      return (symbol, .plain, isGoing ? "\(going) \(what)" : "Asked to \(verb) \(what)", isGoing, nil, transfer.size > 0 ? size : nil)
    }
    if transfer.status == .finished {
      return (symbol, .plain, "\(done) \(what)", false, nil, transfer.done.formatted(.byteCount(style: .file)))
    }
    // Ended before it finished: as far as it got, and how.
    let started = transfer.done > 0
    let title = started ? "Started \(self.lowercasedFirst(going)) \(what)" : "Asked to \(verb) \(what)"
    let amount = started ? sofar : nil
    let (tone, outcome): (HostActivityLine.Tone, String) = switch transfer.status {
    case .stopped:
      (.plain, started ? "Stopped before it finished" : "Stopped before it started")
    case .cancelled:
      (.plain, byYou ? "Cancelled by you" : "Cancelled")
    case .withdrawn:
      (.plain, "Cancelled before it started")
    case .left:
      (.plain, started ? "Left before it finished" : "Left before it started")
    case .expired:
      (.plain, "Not picked up in time")
    case .timedOut:
      (.warning, "Timed out")
    case .noRoom:
      (.warning, "Ran out of disk space")
    case .failed:
      (.warning, "Couldn't be finished")
    case .unshared:
      (.plain, "Ended when file sharing changed")
    case .serverStopped, .asked, .going, .finished:
      // Still going on as the server stopped, however it did.
      (.plain, "Ended when your server stopped")
    }
    return (symbol, tone, title, false, outcome, amount)
  }

  /// Where an article is in the news, by its topic's path.
  private static func newsPlace(_ path: String) -> String {
    path.isEmpty ? "In News" : "In “\(path)”"
  }

  /// Who did something to the news: "You", for what the host did in Settings, which is noted
  /// about no one, and otherwise whoever's it's about.
  private static func newsDoer(of entry: HotlineServerActivity, _ subject: String) -> String {
    entry.visitor == nil && entry.actor == HotlineServerVisitor.host ? "You" : subject
  }

  /// The first line of what someone wrote with something in it, as a glimpse of it.
  private static func firstLine(of text: String) -> String {
    text.split(whereSeparator: \.isNewline).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init) ?? text
  }

  /// The name of what a path from the shared folder leads to.
  private static func itemName(_ path: String) -> String {
    path.split(separator: "/").last.map(String.init) ?? path
  }

  /// Which folder what a path from the shared folder leads to is in, as it's said.
  private static func itemFolder(_ path: String) -> String {
    let folders = path.split(separator: "/").dropLast()
    return folders.isEmpty ? "In the shared folder" : "In “\(folders.joined(separator: "/"))”"
  }

  /// Someone disconnecting or banning someone, as said among what the one who did it did, what
  /// was done to the other, or what happened on the server.
  private static func moderation(_ symbol: String, _ tone: HostActivityLine.Tone, done: String, until: String? = nil, by actor: String, to subject: String, everyone: Bool, byThem: Bool) -> HostActivityLine {
    let until = until.map { " \($0)" } ?? ""
    let title = byThem ? "\(self.capitalized(done)) \(subject)\(until)"
      : everyone ? "\(self.capitalized(actor)) \(done) \(subject)\(until)"
      : "\(self.capitalized(done))\(until), by \(actor)"
    return HostActivityLine(symbol: symbol, tone: tone, title: title)
  }

  // MARK: - Who

  /// Who an entry's about, as it names them: their name then, or where they were from.
  static func subject(of entry: HotlineServerActivity) -> String {
    if let name = entry.name, !name.isEmpty {
      return name
    }
    if entry.visitor == HotlineServerVisitor.host {
      return "The host"
    }
    return entry.address ?? entry.login ?? "Someone"
  }

  /// Who did it, as it's said after "by": "you" for the host, in the app, or their name then.
  static func actor(of entry: HotlineServerActivity) -> String? {
    guard let actor = entry.actor else {
      return nil
    }
    if let name = entry.actorName, !name.isEmpty {
      return name
    }
    return actor == HotlineServerVisitor.host ? "you" : "an admin"
  }

  /// A visitor's name, as the window lists them.
  static func name(of visitor: HotlineServerVisitor) -> String {
    if let name = visitor.name, !name.isEmpty {
      return name
    }
    switch visitor.kind {
    case .host:
      return "Host"
    case .account:
      return self.login(of: visitor)
    case .address:
      return visitor.address ?? String(visitor.id.dropFirst("address:".count))
    }
  }

  /// A visitor's account's login, as it was typed, or as it's known.
  static func login(of visitor: HotlineServerVisitor) -> String {
    visitor.login ?? String(visitor.id.dropFirst("account:".count))
  }

  /// What the window lists under a visitor's name: who they are, and anything to know.
  static func summary(of visitor: HotlineServerVisitor) -> String {
    let also = visitor.otherNames.isEmpty ? nil : "also " + visitor.otherNames.map { "“\($0)”" }.formatted(.list(type: .and))
    let visits = visitor.visits == 1 ? "1 visit" : "\(visitor.visits.formatted()) visits"
    switch visitor.kind {
    case .host:
      return "This Mac"
    case .account:
      return self.joined("Account \(self.login(of: visitor))", also ?? visits) ?? ""
    case .address:
      guard visitor.visits > 0 else {
        return self.trouble(of: visitor) ?? "Never came in"
      }
      return self.joined("Guest", also ?? visits) ?? ""
    }
  }

  /// What the window says of a visitor above their activity, as "Guest · 192.168.1.31 · 3 visits".
  static func details(of visitor: HotlineServerVisitor, isOn: Bool) -> String {
    var parts: [String] = []
    switch visitor.kind {
    case .host:
      parts.append("This Mac")
    case .account:
      parts.append("Account \(self.login(of: visitor))")
    case .address:
      if visitor.visits > 0 {
        parts.append("Guest")
      }
    }
    if let address = visitor.address, visitor.kind != .host, address != self.name(of: visitor) {
      parts.append(address)
    }
    if visitor.visits > 0 {
      parts.append(visitor.visits == 1 ? "1 visit" : "\(visitor.visits.formatted()) visits")
    }
    if let trouble = self.trouble(of: visitor) {
      parts.append(self.lowercasedFirst(trouble))
    }
    if isOn {
      parts.append("on now")
    }
    return parts.joined(separator: " · ")
  }

  /// How often they were turned away, or failed to log in, if they were.
  static func trouble(of visitor: HotlineServerVisitor) -> String? {
    if visitor.turnedAway > 0 {
      return visitor.turnedAway == 1 ? "Turned away once" : "Turned away \(visitor.turnedAway.formatted()) times"
    }
    if visitor.failedLogins > 0 {
      return visitor.failedLogins == 1 ? "Failed to log in once" : "Failed to log in \(visitor.failedLogins.formatted()) times"
    }
    return nil
  }

  // MARK: - Words

  static func reason(_ reason: HotlineServerActivity.Reason?) -> String {
    switch reason {
    case .tooOften:
      "Connecting too often"
    case .tooMany:
      "Too many connections at once"
    case .banned:
      "Banned"
    case .lockedOut:
      "Too many failed logins"
    case .noGuests:
      "Guests can't come in"
    case .insecure:
      "Not connecting securely"
    case .notHotline:
      "Not a Hotline client"
    case .tooSlow:
      "Taking too long to come in"
    case .full:
      "Your server was full"
    case .busy:
      "Too many connecting at once"
    case .notReading:
      "Stopped reading"
    case .accountDeleted:
      "Their account was deleted"
    case .outsideNetwork:
      "Not on your network"
    case .flooding:
      "Sending too much, too fast"
    case nil:
      "For no reason given"
    }
  }

  /// The app someone connected with, by the version it gave: classic Hotline's, from 1.5 on, as
  /// "Hotline 1.9", or nil for others, whose numbers, like this app's 123, don't say which they are.
  static func app(_ version: Int) -> String? {
    guard version >= 150, version < 1_000 else {
      return nil
    }
    let (major, minor, patch) = (version / 100, version / 10 % 10, version % 10)
    return patch == 0 ? "Hotline \(major).\(minor)" : "Hotline \(major).\(minor).\(patch)"
  }

  /// Everyone's, under their heading: how many people have been seen, and how many are connected,
  /// for a server that's on, or that it's off, for nil.
  static func everyone(seen: Int, connected: Int?) -> String {
    let seen = seen == 1 ? "1 person seen" : "\(seen.formatted()) people seen"
    guard let connected else {
      return "\(seen) · your server's off"
    }
    switch connected {
    case 0:
      return "\(seen) · nobody is connected right now"
    case 1:
      return "\(seen) · 1 person connected"
    default:
      return "\(seen) · \(connected.formatted()) people connected"
    }
  }

  /// A day's heading: Today or Yesterday, with its date, as "Monday, December 1", or for days
  /// before, the date alone, with its year when it isn't this one's.
  static func heading(of day: Date, now: Date = .now, calendar: Calendar = .current) -> (title: String, date: String?) {
    let sameYear = calendar.isDate(day, equalTo: now, toGranularity: .year)
    let date = day.formatted(sameYear ? .dateTime.weekday(.wide).month(.wide).day() : .dateTime.weekday(.wide).month(.wide).day().year())
    if calendar.isDate(day, inSameDayAs: now) {
      return ("Today", date)
    }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
      return ("Yesterday", date)
    }
    return (date, nil)
  }

  /// How long something kept happening, for things counted together, as "In 2 minutes".
  static func span(_ entry: HotlineServerActivity) -> String? {
    guard entry.count > 1, let ended = entry.ended else {
      return nil
    }
    return self.span(from: entry.started, to: ended)
  }

  /// How long it was from one time to another, as "In under a minute" or "Over 2 hours".
  static func span(from start: Date, to end: Date) -> String {
    let seconds = end.timeIntervalSince(start)
    guard seconds >= 60 else {
      return "In under a minute"
    }
    let duration = self.duration(from: start, to: end)
    return seconds < 3_600 ? "In \(duration)" : "Over \(duration)"
  }

  /// Scans folded together, as their row says them: from how many addresses, how many times in
  /// all, and over how long, and what they most likely were.
  static func scans(_ entries: [HotlineServerActivity]) -> HostActivityLine {
    let addresses = Set(entries.map { $0.address ?? $0.visitor ?? "" }).count
    let tries = entries.reduce(0) { $0 + $1.count }
    let who = addresses == 1 ? "1 address was turned away" : "\(addresses.formatted()) addresses were turned away"
    let title = tries > addresses ? "\(who) \(tries.formatted()) times" : who
    let start = entries.map(\.started).min() ?? .now
    let end = entries.map { $0.ended ?? $0.started }.max() ?? start
    return HostActivityLine(symbol: "hand.raised", title: title, subtitle: self.joined("Not Hotline clients, most likely automated scans", self.span(from: start, to: end)))
  }

  /// How long something's been on, once it's been a minute, as "1 minute" or "3 hours", or nil
  /// before then. A second's leeway lets a minute counted from `start` be one.
  static func uptime(since start: Date, at now: Date) -> String? {
    now.timeIntervalSince(start) >= 59 ? self.duration(from: start, to: now) : nil
  }

  /// How long, in its largest unit, as "2 minutes" or "3 hours".
  static func duration(from start: Date, to end: Date) -> String {
    let seconds = max(60, end.timeIntervalSince(start))
    return Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide, maximumUnitCount: 1, fractionalPart: .hide(rounded: .toNearestOrAwayFromZero)))
  }

  /// What there is of `parts`, with dots between.
  static func joined(_ parts: String?...) -> String? {
    let parts = parts.compactMap { $0 }.filter { !$0.isEmpty }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  static func capitalized(_ text: String) -> String {
    text.prefix(1).uppercased() + text.dropFirst()
  }

  static func lowercasedFirst(_ text: String) -> String {
    text.prefix(1).lowercased() + text.dropFirst()
  }
}
#endif
