import AppCore
import AppKit
import CoreGraphics
import FeatureSupport
import Foundation
import SwiftUI
import Testing

@testable import FeatureWorkspace

/// Renders the picture controls offscreen for review against the mock-ups. Writes PNGs only when `EARMARK_RENDER_DIR` is set.
@MainActor
@Suite("Chat pictures: offscreen render")
struct ChatPictureRenderTests {
    private func frame() -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.93, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
        context.setFillColor(CGColor(gray: 0.7, alpha: 1))
        context.fill(CGRect(x: 60, y: 300, width: 520, height: 120))
        let image = NSBitmapImageRep(cgImage: context.makeImage()!)
        return image.representation(using: .png, properties: [:]) ?? Data()
    }

    private func render<V: View>(_ view: V, size: CGSize, dark: Bool, to name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["EARMARK_RENDER_DIR"] else { return }
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: directory).appending(path: "\(name)-\(dark ? "dark" : "light").png"))
    }

    private func workspace(_ route: AIRoute) async -> WorkspaceModel {
        let id = TranscriptID()
        let header = Transcript(id: id, title: "Release planning", source: .meeting, languages: ["en"])
        var services = AppServices.preview()
        services.transcripts = InMemoryTranscripts(items: [header], segments: [header.id: [Segment(start: 0, end: 4, text: "hello")]])
        var scripted = ScriptedIntelligence()
        scripted.chosen = route
        services.workspace = .inMemory(intelligence: scripted)
        let model = WorkspaceModel(transcriptID: id, services: services)
        await model.refreshTranscript()
        model.screenUnavailableReason = { nil }
        model.screenFrame = { [frame = frame()] in frame }
        model.currentTime = { 768 }
        return model
    }

    @Test func theAttachChipAndTheSentBubbleRender() async throws {
        for dark in [false, true] {
            let cloud = await workspace(AIRoute(provider: .claudeAPI, model: "claude-sonnet-5-5"))
            await cloud.attachScreen()
            try render(ChatView(workspace: cloud), size: CGSize(width: 380, height: 560), dark: dark, to: "attached-claude")
            let apple = await workspace(.apple)
            await apple.attachScreen()
            try render(ChatView(workspace: apple), size: CGSize(width: 380, height: 560), dark: dark, to: "attached-apple")
            let code = await workspace(AIRoute(provider: .claudeCode))
            await code.attachScreen()
            try render(ChatView(workspace: code), size: CGSize(width: 380, height: 560), dark: dark, to: "attached-claudecode")
            let none = await workspace(AIRoute(provider: .claudeAPI, model: "claude-sonnet-5-5"))
            none.screenUnavailableReason = { "Video is off for this meeting." }
            try render(ChatView(workspace: none), size: CGSize(width: 380, height: 360), dark: dark, to: "nothing-to-attach")
            try render(
                PictureConsentSheet(chat: cloud.chat, provider: .claudeAPI), size: CGSize(width: 400, height: 260), dark: dark,
                to: "consent")
        }
    }
}
