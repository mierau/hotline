#if os(macOS)
import Foundation

/// The type and creator codes classic Macs gave files, for a file that has none of its own, from
/// what its name ends in. Classic clients show icons, and open files, by them.
enum HotlineServerFileTypes {
  /// The codes for a file named `name`, as four bytes each, or a plain binary file's for one whose
  /// ending isn't known.
  static func codes(forName name: String) -> (type: UInt32, creator: UInt32) {
    let ending = (name as NSString).pathExtension.lowercased()
    let (type, creator) = Self.byEnding[ending] ?? ("BINA", "????")
    return (Self.code(type), Self.code(creator))
  }

  /// Four characters as the four bytes they're sent as.
  static func code(_ text: String) -> UInt32 {
    var code: UInt32 = 0
    for byte in text.utf8.prefix(4) {
      code = code << 8 | UInt32(byte)
    }
    return code
  }

  /// What a type or creator code says, as text, read as classic Macs wrote them.
  static func text(_ code: UInt32) -> String {
    let bytes = [UInt8(code >> 24 & 0xFF), UInt8(code >> 16 & 0xFF), UInt8(code >> 8 & 0xFF), UInt8(code & 0xFF)]
    return String(bytes: bytes, encoding: .macOSRoman) ?? ""
  }

  private static let byEnding: [String: (String, String)] = [
    // Text
    "txt": ("TEXT", "ttxt"), "text": ("TEXT", "ttxt"), "md": ("TEXT", "ttxt"), "markdown": ("TEXT", "ttxt"),
    "nfo": ("TEXT", "ttxt"), "log": ("TEXT", "ttxt"), "csv": ("TEXT", "ttxt"), "json": ("TEXT", "ttxt"),
    "xml": ("TEXT", "ttxt"), "html": ("TEXT", "MOSS"), "htm": ("TEXT", "MOSS"), "rtf": ("RTF ", "MSWD"),
    "c": ("TEXT", "CWIE"), "h": ("TEXT", "CWIE"), "cp": ("TEXT", "CWIE"), "cpp": ("TEXT", "CWIE"),
    "swift": ("TEXT", "ttxt"),
    // Documents
    "pdf": ("PDF ", "CARO"), "doc": ("W8BN", "MSWD"), "xls": ("XLS8", "XCEL"), "ppt": ("SLD8", "PPT3"),
    // Archives
    "sit": ("SITD", "SIT!"), "sitx": ("SITX", "SITx"), "sea": ("APPL", "aust"), "hqx": ("TEXT", "SITx"),
    "bin": ("SIT!", "SITx"), "zip": ("ZIP ", "SITx"), "gz": ("Gzip", "SITx"), "tgz": ("Gzip", "SITx"),
    "tar": ("TARF", "SITx"),
    // Disk images
    "img": ("rohd", "ddsk"), "dmg": ("rohd", "ddsk"), "smi": ("APPL", "oneb"), "toast": ("CDr3", "Ezcd"),
    // Pictures
    "gif": ("GIFf", "ogle"), "jpg": ("JPEG", "ogle"), "jpeg": ("JPEG", "ogle"), "png": ("PNGf", "ogle"),
    "bmp": ("BMPf", "ogle"), "tif": ("TIFF", "ogle"), "tiff": ("TIFF", "ogle"), "pct": ("PICT", "ogle"),
    "pict": ("PICT", "ogle"), "psd": ("8BPS", "8BIM"),
    // Sound and video
    "mp3": ("MPG3", "TVOD"), "m4a": ("M4A ", "TVOD"), "aif": ("AIFF", "TVOD"), "aiff": ("AIFF", "TVOD"),
    "wav": ("WAVE", "TVOD"), "mid": ("Midi", "TVOD"), "midi": ("Midi", "TVOD"), "mov": ("MooV", "TVOD"),
    "mp4": ("mpg4", "TVOD"), "m4v": ("M4V ", "TVOD"), "mpg": ("MPEG", "TVOD"), "mpeg": ("MPEG", "TVOD"),
    "avi": ("VfW ", "TVOD"), "swf": ("SWFL", "SWF2"),
    // Hotline's own
    "hpf": ("HTft", "HTLC"), "hbm": ("HTbm", "HTLC"),
  ]
}
#endif
