import AppCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What a stored chat picture says about how it was sent (SCR-028). Words only: never the text that was read from the picture.
public struct ChatPictureNote: Codable, Sendable, Equatable {
    /// How the picture reached the AI.
    public enum Delivery: String, Codable, Sendable {
        /// The picture itself went to a provider that reads pictures.
        case picture
        /// Only the text read from it on this Mac was sent; the picture stayed here.
        case text
    }
    public var kind: AIImageAttachment.Kind
    public var label: String
    public var provider: AIProviderID
    public var model: String?
    public var delivery: Delivery
    public var mediaType: String
    public var bytes: Int
    public var createdAt: Date
    /// True once the request was handed to the provider. A question that failed before that (no consent, no text could be read)
    /// shows its picture as not sent.
    public var sent: Bool

    public init(
        kind: AIImageAttachment.Kind, label: String, provider: AIProviderID, model: String? = nil, delivery: Delivery,
        mediaType: String, bytes: Int, createdAt: Date = Date(), sent: Bool = false
    ) {
        self.sent = sent
        self.kind = kind
        self.label = label
        self.provider = provider
        self.model = model
        self.delivery = delivery
        self.mediaType = mediaType
        self.bytes = bytes
        self.createdAt = createdAt
    }
}

/// The pictures attached to chat questions, kept with the chat on this Mac: `Attachments/<transcript>/chat/<message>.jpg|png`
/// and a small `<message>.json` note beside each. Under `Attachments`, they are counted in storage, move with the library and go
/// with the transcript (`AttachmentPurge`). Nothing here is logged.
public struct ChatPictureStore: Sendable {
    public static let folderName = "chat"
    private let root: @Sendable () async -> URL

    /// - Parameter root: the library's `Attachments` folder.
    public init(root: @escaping @Sendable () async -> URL) { self.root = root }

    public static func folder(in root: URL, of transcript: TranscriptID) -> URL {
        root.appending(path: transcript.rawValue.uuidString, directoryHint: .isDirectory)
            .appending(path: folderName, directoryHint: .isDirectory)
    }

    private func folder(of transcript: TranscriptID) async -> URL { Self.folder(in: await root(), of: transcript) }

    private static func name(_ message: ChatMessageID) -> String { message.rawValue.uuidString }

    private static func fileExtension(_ mediaType: String) -> String { mediaType == "image/png" ? "png" : "jpg" }

    public func save(_ picture: AIImageAttachment, note: ChatPictureNote, message: ChatMessageID, transcript: TranscriptID) async throws {
        let folder = await folder(of: transcript)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = Self.name(message)
        try picture.png.write(to: folder.appending(path: "\(stem).\(Self.fileExtension(note.mediaType))"), options: .atomic)
        try JSONEncoder().encode(note).write(to: folder.appending(path: "\(stem).json"), options: .atomic)
    }

    /// Changes who the picture went to (the answer was written by another provider, for example after a retry).
    public func update(_ note: ChatPictureNote, message: ChatMessageID, transcript: TranscriptID) async {
        let url = await folder(of: transcript).appending(path: "\(Self.name(message)).json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? JSONEncoder().encode(note).write(to: url, options: .atomic)
    }

    /// The note of every message that carried a picture, by message ID.
    public func notes(for transcript: TranscriptID) async -> [ChatMessageID: ChatPictureNote] {
        let folder = await folder(of: transcript)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var found: [ChatMessageID: ChatPictureNote] = [:]
        for name in names where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.dropLast(5))),
                let data = try? Data(contentsOf: folder.appending(path: name)),
                let note = try? JSONDecoder().decode(ChatPictureNote.self, from: data)
            else { continue }
            found[ChatMessageID(id)] = note
        }
        return found
    }

    /// The stored picture; nil when the file is gone ("Picture removed").
    public func data(of message: ChatMessageID, in transcript: TranscriptID) async -> Data? {
        let folder = await folder(of: transcript)
        for ext in ["jpg", "png"] {
            if let data = try? Data(contentsOf: folder.appending(path: "\(Self.name(message)).\(ext)")) { return data }
        }
        return nil
    }

    /// The stored picture's file; nil when it is gone. Used by Export, which copies it only when the user includes pictures.
    public func url(of message: ChatMessageID, in transcript: TranscriptID) async -> URL? {
        let folder = await folder(of: transcript)
        for ext in ["jpg", "png"] {
            let url = folder.appending(path: "\(Self.name(message)).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Clear chat: every picture of one conversation.
    public func clear(_ transcript: TranscriptID) async {
        try? FileManager.default.removeItem(at: await folder(of: transcript))
        await removeEmptyParent(of: transcript)
    }

    /// Clear all chats.
    public func clearAll() async {
        let base = await root()
        let transcripts = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        for name in transcripts {
            let chat = base.appending(path: name, directoryHint: .isDirectory).appending(path: Self.folderName, directoryHint: .isDirectory)
            guard FileManager.default.fileExists(atPath: chat.path) else { continue }
            try? FileManager.default.removeItem(at: chat)
            if let id = UUID(uuidString: name) { await removeEmptyParent(of: TranscriptID(id)) }
        }
    }

    /// A meeting's live draft hands its chat to the final transcript. Safe to run twice.
    public func move(from draft: TranscriptID, to final: TranscriptID) async {
        guard draft != final else { return }
        let source = await folder(of: draft)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: source.path), !names.isEmpty else { return }
        let target = await folder(of: final)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        var movedAll = true
        for name in names where !name.hasPrefix(".") {
            let destination = target.appending(path: name)
            if FileManager.default.fileExists(atPath: destination.path) { continue }
            do { try FileManager.default.moveItem(at: source.appending(path: name), to: destination) } catch { movedAll = false }
        }
        // The draft's folder is the only copy of what did not move: keep it, so a later run can try again.
        if movedAll { await clear(draft) }
    }

    private func removeEmptyParent(of transcript: TranscriptID) async {
        let parent = await folder(of: transcript).deletingLastPathComponent()
        if let left = try? FileManager.default.contentsOfDirectory(atPath: parent.path), left.allSatisfy({ $0 == ".DS_Store" }) {
            try? FileManager.default.removeItem(at: parent)
        }
    }
}

/// Brings a picture to the size the chat keeps and sends: a long edge of at most 1568 pixels, as JPEG, under 3.5 MB. The
/// Intelligence package checks the same limits again before anything is sent.
public enum PictureCompression {
    public static let longEdge = 1568
    public static let maxBytes = 3_500_000

    /// nil when `data` is not a picture that can be read.
    public static func compact(_ data: Data, kind: AIImageAttachment.Kind, label: String) -> AIImageAttachment? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longEdge,
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        image = flattened(image)
        for quality in [0.82, 0.65, 0.5, 0.35] {
            if let jpeg = encode(image, quality: quality), jpeg.count <= maxBytes {
                return AIImageAttachment(kind: kind, png: jpeg, label: label, mediaType: "image/jpeg")
            }
        }
        return nil
    }

    private static func flattened(_ image: CGImage) -> CGImage {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return image }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage() ?? image
    }

    private static func encode(_ image: CGImage, quality: Double) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
