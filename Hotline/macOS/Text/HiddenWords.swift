import AppKit

/// Swearing and slurs, hidden wherever others' words show, while Settings has them hidden, as
/// `HotlineOffensiveWords` finds and hides them. Only how they're shown changes. What's sent and
/// kept is as it was.
enum HiddenWords {
  /// Whether they're hidden: as Settings has it, or until that's chosen, on a child's Mac, where
  /// Communication Safety is on.
  static var isOn: Bool {
    Prefs.shared.hideOffensiveWords ?? (SensitiveContent.intervention == .descriptive)
  }

  /// Hides them in text that's shown, which keeps its length, and what's set on each part of it, so
  /// a link with one in it still goes where it did.
  static func hide(in text: NSMutableAttributedString) {
    for (range, replacement) in HotlineOffensiveWords.replacements(in: text.string) {
      text.replaceCharacters(in: range, with: replacement)
    }
  }

  /// Plain text with them hidden, as a notification's.
  static func hidden(_ text: String) -> String {
    HotlineOffensiveWords.hidden(text)
  }
}

extension String {
  /// As it's shown, with swearing and slurs hidden while Settings has them hidden. A view showing it
  /// is shown again when that changes.
  var hidingOffensiveWords: String {
    HiddenWords.isOn ? HiddenWords.hidden(self) : self
  }
}

extension AttributedString {
  /// As it's shown, as a string is, keeping its links where they were, and going where they did.
  var hidingOffensiveWords: AttributedString {
    guard HiddenWords.isOn else {
      return self
    }
    let text = NSMutableAttributedString(self)
    HiddenWords.hide(in: text)
    return AttributedString(text)
  }
}
