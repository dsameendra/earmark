import AppCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A picture ready to be sent: bounded in size and dimensions (SCR-028).
public struct PreparedImage: Sendable, Equatable {
    public var data: Data
    /// `image/jpeg` or `image/png`.
    public var mediaType: String
    public var width: Int
    public var height: Int
    public var kind: AIImageAttachment.Kind
    public var label: String
}

/// Text read from a picture on this Mac, with the words that say where it came from.
public struct ReadText: Sendable, Equatable {
    public var label: String
    public var text: String
    public init(label: String, text: String) {
        self.label = label
        self.text = text
    }
}

/// What a chat question carries besides its words. A picture is in `images` only for a provider that is sent pictures; every
/// other provider gets `readTexts` and no picture.
public struct ChatPictures: Sendable, Equatable {
    public var images: [PreparedImage]
    public var readTexts: [ReadText]
    public init(images: [PreparedImage] = [], readTexts: [ReadText] = []) {
        self.images = images
        self.readTexts = readTexts
    }
    public var isEmpty: Bool { images.isEmpty && readTexts.isEmpty }
}

public enum PictureLimits {
    /// The long edge a picture is reduced to. Claude downsizes anything larger itself, so more would only cost more.
    public static let longEdge = 1568
    /// Encoded bytes. Base64 adds a third, and the Claude API takes 5 MB of base64 per image.
    public static let maxBytes = 3_500_000
    /// Pictures larger than this are not even decoded.
    public static let maxInputBytes = 40_000_000
    public static let maxInputPixels = 100_000_000
    /// The interface attaches one; the service accepts a few.
    public static let maxPictures = 4
    /// Most text read from one picture that is sent. Less when the model's window is small.
    public static let maxReadCharacters = 6000
}

public enum PictureError: Error, Equatable, Sendable {
    case unreadable
    case tooLarge
    case tooMany
}

public enum PicturePreparation {
    /// Decodes `data`, reduces it to the limits and encodes it again. A picture already within them is returned as it is, so
    /// preparing twice changes nothing. PNG stays PNG only when it is small (screens of text); everything else is JPEG.
    public static func prepare(
        _ attachment: AIImageAttachment, longEdge: Int = PictureLimits.longEdge, maxBytes: Int = PictureLimits.maxBytes
    ) throws -> PreparedImage {
        let data = attachment.png
        guard data.count <= PictureLimits.maxInputBytes else { throw PictureError.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw PictureError.unreadable
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard width > 0, height > 0 else { throw PictureError.unreadable }
        guard width * height <= PictureLimits.maxInputPixels else { throw PictureError.tooLarge }
        let type = CGImageSourceGetType(source) as String?
        let known = type == UTType.jpeg.identifier ? "image/jpeg" : (type == UTType.png.identifier ? "image/png" : nil)
        if let known, max(width, height) <= longEdge, data.count <= maxBytes {
            return PreparedImage(data: data, mediaType: known, width: width, height: height, kind: attachment.kind, label: attachment.label)
        }
        var edge = longEdge
        while true {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw PictureError.unreadable }
            if let encoded = encode(image, maxBytes: maxBytes) {
                return PreparedImage(
                    data: encoded.data, mediaType: encoded.mediaType, width: image.width, height: image.height, kind: attachment.kind,
                    label: attachment.label)
            }
            // Still too big at the lowest quality: make it smaller.
            edge = edge * 3 / 4
            guard edge >= 160 else { throw PictureError.tooLarge }
        }
    }

    private static func encode(_ image: CGImage, maxBytes: Int) -> (data: Data, mediaType: String)? {
        // Text on a screen stays sharp as PNG; keep it when it is small.
        if let png = data(of: image, type: UTType.png, quality: nil), png.count <= min(1_200_000, maxBytes), !hasAlpha(image) {
            return (png, "image/png")
        }
        for quality in [0.85, 0.7, 0.55, 0.4] {
            if let jpeg = data(of: flattened(image), type: UTType.jpeg, quality: quality), jpeg.count <= maxBytes {
                return (jpeg, "image/jpeg")
            }
        }
        return nil
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }

    /// JPEG has no transparency: put the picture on white.
    private static func flattened(_ image: CGImage) -> CGImage {
        guard hasAlpha(image), let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return image }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage() ?? image
    }

    private static func data(of image: CGImage, type: UTType, quality: Double?) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        var options: [CFString: Any] = [:]
        if let quality { options[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}

/// Reads the text in a picture on this Mac (Vision). Nothing leaves the Mac.
public enum ScreenText {
    /// Empty when the picture has no readable text.
    public static func read(_ attachment: AIImageAttachment, maxCharacters: Int = PictureLimits.maxReadCharacters) async -> String {
        guard let source = CGImageSourceCreateWithData(attachment.png as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            let text = try? await DocumentTextExtractor.recognize(image)
        else { return "" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > maxCharacters ? String(trimmed.prefix(maxCharacters)) : trimmed
    }
}
