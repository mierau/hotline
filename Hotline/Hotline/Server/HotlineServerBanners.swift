#if os(macOS)
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A banner as a server sends it: 468 × 60, a JPEG, or a GIF when it moves.
public struct HotlineServerBannerImage: Sendable, Equatable, Identifiable {
  public enum Kind: String, Sendable, Codable {
    case jpeg
    case gif

    /// The type code classic clients are told a banner is.
    var typeCode: UInt32 {
      switch self {
      case .jpeg: "JPEG".fourCharCode()
      case .gif: "GIFf".fourCharCode()
      }
    }
  }

  public let id: UUID
  public let data: Data
  public let kind: Kind

  public init(id: UUID, data: Data, kind: Kind) {
    self.id = id
    self.data = data
    self.kind = kind
  }
}

/// Makes any picture a banner: scaled to fill 468 × 60 and cropped to it, centered, so no one has
/// to get the size right themselves.
public enum HotlineServerBanners {
  public static let size = CGSize(width: 468, height: 60)
  /// The most a banner can be, which is what Hotline's client keeps of one.
  public static let maximumBytes = 4 * 1024 * 1024

  public enum Failure: Error {
    /// It isn't a picture ImageIO can read.
    case unreadable
    case unwritable
  }

  /// `data` as a banner. A still picture becomes a JPEG, and one that moves a GIF with each
  /// frame's timing kept, unless that's more than `maximumBytes`, when its first frame does.
  public static func render(_ data: Data, id: UUID = UUID(), maximumBytes: Int = Self.maximumBytes) throws -> HotlineServerBannerImage {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
      throw Failure.unreadable
    }
    if CGImageSourceGetCount(source) > 1, let gif = try? self.animation(from: source), gif.count <= maximumBytes {
      return HotlineServerBannerImage(id: id, data: gif, kind: .gif)
    }
    guard let image = self.orientedImage(from: source) else {
      throw Failure.unreadable
    }
    return HotlineServerBannerImage(id: id, data: try self.jpeg(self.filled(image)), kind: .jpeg)
  }

  // MARK: -

  /// The first picture, turned upright as its orientation says.
  private static func orientedImage(from source: CGImageSource) -> CGImage? {
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else {
      return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    let longest = max(width, height)
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: longest,
    ] as CFDictionary)
  }

  /// `image` scaled to cover the banner and cropped to it, centered, on white for any that's clear.
  static func filled(_ image: CGImage) -> CGImage? {
    let width = Int(self.size.width)
    let height = Int(self.size.height)
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
      return nil
    }
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.interpolationQuality = .high
    let scale = max(self.size.width / CGFloat(image.width), self.size.height / CGFloat(image.height))
    let drawn = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
    context.draw(image, in: CGRect(x: (self.size.width - drawn.width) / 2, y: (self.size.height - drawn.height) / 2, width: drawn.width, height: drawn.height))
    return context.makeImage()
  }

  private static func jpeg(_ image: CGImage?) throws -> Data {
    guard let image else {
      throw Failure.unwritable
    }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
      throw Failure.unwritable
    }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
      throw Failure.unwritable
    }
    return data as Data
  }

  /// Every frame filled to the banner, as a GIF that loops, with each frame's delay as it was.
  private static func animation(from source: CGImageSource) throws -> Data {
    let count = min(CGImageSourceGetCount(source), 500)
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, count, nil) else {
      throw Failure.unwritable
    }
    CGImageDestinationSetProperties(destination, [
      kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
    ] as CFDictionary)
    for index in 0..<count {
      guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil), let filled = self.filled(frame) else {
        continue
      }
      CGImageDestinationAddImage(destination, filled, [
        kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: self.delay(of: index, in: source)],
      ] as CFDictionary)
    }
    guard CGImageDestinationFinalize(destination) else {
      throw Failure.unwritable
    }
    return data as Data
  }

  /// How long a frame shows, from whichever animated format it came in, or a tenth of a second.
  static func delay(of index: Int, in source: CGImageSource) -> Double {
    let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
    let formats: [(CFString, CFString, CFString)] = [
      (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
      (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
      (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
      (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime),
    ]
    for (dictionary, unclamped, clamped) in formats {
      if let frame = properties[dictionary] as? [CFString: Any],
         let delay = (frame[unclamped] as? Double) ?? (frame[clamped] as? Double), delay > 0 {
        return delay
      }
    }
    return 0.1
  }
}
#endif
