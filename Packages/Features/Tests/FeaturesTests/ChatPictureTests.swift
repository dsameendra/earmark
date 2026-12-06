import AppCore
import AppCoreTesting
import CoreGraphics
import FeatureSettings
import FeatureWorkspace
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import FeatureSupport

/// SCR-028: pictures attached to chat questions. No network, no prompt, no real model.
private func png(width: Int = 1600, height: Int = 900) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 0.9, green: 0.4, blue: 0.1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return output as Data
}

private func tempRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "earmark-pictures-\(UUID().uuidString)", directoryHint: .isDirectory)
}

private func note(_ provider: AIProviderID = .claudeAPI, sent: Bool = true) -> ChatPictureNote {
    ChatPictureNote(
        kind: .screen, label: "Screen at 12:48", provider: provider, model: nil, delivery: provider.canReadImages ? .picture : .text,
        mediaType: "image/jpeg", bytes: 10, createdAt: Date(timeIntervalSince1970: 1_000), sent: sent)
}

private func picture() -> AIImageAttachment {
    AIImageAttachment(kind: .screen, png: Data("jpeg-bytes".utf8), label: "Screen at 12:48", mediaType: "image/jpeg")
}

@Suite("Chat pictures: the store")
struct ChatPictureStoreTests {
    @Test func aPictureAndItsNoteAreKeptUnderAttachmentsAndReadBack() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatPictureStore(root: { root })
        let transcript = TranscriptID()
        let message = ChatMessageID()
        try await store.save(picture(), note: note(), message: message, transcript: transcript)
        #expect(await store.notes(for: transcript)[message] == note())
        #expect(await store.data(of: message, in: transcript) == picture().png)
        let folder = ChatPictureStore.folder(in: root, of: transcript)
        #expect(folder.path.hasPrefix(root.path) && folder.lastPathComponent == "chat")
        #expect(await store.notes(for: TranscriptID()).isEmpty)
        await store.update(note(.apple), message: message, transcript: transcript)
        #expect(await store.notes(for: transcript)[message]?.provider == .apple)
    }

    @Test func clearingOneConversationAndClearingAllChatsRemoveFilesAndNotes() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatPictureStore(root: { root })
        let (a, b) = (TranscriptID(), TranscriptID())
        let (one, two) = (ChatMessageID(), ChatMessageID())
        try await store.save(picture(), note: note(), message: one, transcript: a)
        try await store.save(picture(), note: note(), message: two, transcript: b)
        await store.clear(a)
        let goneData = await store.data(of: one, in: a)
        let goneNotes = await store.notes(for: a)
        #expect(goneData == nil && goneNotes.isEmpty)
        #expect(await store.data(of: two, in: b) != nil)
        await store.clearAll()
        let allData = await store.data(of: two, in: b)
        let allNotes = await store.notes(for: b)
        #expect(allData == nil && allNotes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: b.description).path))
    }

    @Test func aMeetingDraftHandsItsPicturesToTheFinalTranscriptAndTwiceIsHarmless() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatPictureStore(root: { root })
        let (draft, final) = (TranscriptID(), TranscriptID())
        let message = ChatMessageID()
        try await store.save(picture(), note: note(), message: message, transcript: draft)
        await store.move(from: draft, to: final)
        await store.move(from: draft, to: final)
        #expect(await store.data(of: message, in: final) == picture().png)
        #expect(await store.data(of: message, in: draft) == nil)
        #expect(await store.notes(for: final)[message] != nil)
    }

    @Test func aPictureThatCouldNotMoveStaysInTheDraftUntilItCan() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatPictureStore(root: { root })
        let (draft, final) = (TranscriptID(), TranscriptID())
        let message = ChatMessageID()
        try await store.save(picture(), note: note(), message: message, transcript: draft)
        // The final transcript's chat folder cannot be written to.
        let target = ChatPictureStore.folder(in: root, of: final)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: target.path)
        await store.move(from: draft, to: final)
        #expect(await store.data(of: message, in: draft) == picture().png)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        await store.move(from: draft, to: final)
        #expect(await store.data(of: message, in: final) == picture().png)
        #expect(await store.data(of: message, in: draft) == nil)
    }

    @Test func aMissingFileIsNilSoTheBubbleCanSayPictureRemoved() async {
        let store = ChatPictureStore(root: { tempRoot() })
        #expect(await store.data(of: ChatMessageID(), in: TranscriptID()) == nil)
    }

    @Test func purgingATranscriptRemovesItsPicturesDraftsIncludedWithOrWithoutFiles() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatPictureStore(root: { root })
        let draft = Transcript(title: "M", source: .meeting)
        let final = Transcript(title: "M", source: .meeting, revisionOf: draft.id)
        let other = Transcript(title: "Other", source: .file)
        let message = ChatMessageID()
        try await store.save(picture(), note: note(), message: message, transcript: draft.id)
        try await store.save(picture(), note: note(), message: ChatMessageID(), transcript: other.id)
        let repo = InMemoryTranscripts(items: [draft, final, other])
        let purger = MediaPurger(
            transcripts: repo, media: nil, meetings: nil, roots: { [root] }, attachments: AttachmentPurge(root: { root }, paths: { _ in [] }))
        try await purger.purge([final.id])
        #expect(await store.data(of: message, in: draft.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: draft.id.description).path))
        // Another transcript's pictures stay.
        #expect(await store.notes(for: other.id).count == 1)
    }

    @Test func picturesCountInLibraryStorageAndMoveWithTheLibrary() async throws {
        let box = tempRoot()
        defer { try? FileManager.default.removeItem(at: box) }
        let base = box.appending(path: "base", directoryHint: .isDirectory)
        let target = box.appending(path: "target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let attachments = LibraryLocation.attachmentsRoot(base: base)
        let store = ChatPictureStore(root: { attachments })
        let transcript = TranscriptID()
        let message = ChatMessageID()
        let big = AIImageAttachment(kind: .screen, png: Data(repeating: 9, count: 200_000), label: "Screen", mediaType: "image/jpeg")
        try await store.save(big, note: note(), message: message, transcript: transcript)
        // The library figure is the Library and Attachments folders: the picture is in it.
        #expect(DiskMeasure.bytes(of: [LibraryLocation.libraryRoot(base: base), attachments]) >= 200_000)
        let plan = try StorageRelocation.plan(from: base, to: target, movesMeetings: false)
        #expect(plan.folders.contains("Attachments") && plan.bytes >= 200_000)
        try StorageRelocation.move(plan)
        let moved = ChatPictureStore(root: { LibraryLocation.attachmentsRoot(base: target) })
        #expect(await moved.data(of: message, in: transcript)?.count == 200_000)
        #expect(await moved.notes(for: transcript)[message] != nil)
    }

    @Test func compressionReducesALargePictureToTheLimitsAndRefusesNonsense() throws {
        let large = png(width: 4000, height: 2400)
        let compact = try #require(PictureCompression.compact(large, kind: .screen, label: "Screen"))
        #expect(compact.mediaType == "image/jpeg" && compact.png.count <= PictureCompression.maxBytes)
        let source = try #require(CGImageSourceCreateWithData(compact.png as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let width = try #require(properties[kCGImagePropertyPixelWidth] as? Int)
        #expect(width <= PictureCompression.longEdge)
        #expect(PictureCompression.compact(Data("no".utf8), kind: .slide, label: "x") == nil)
    }
}

/// Records what each chat question carried.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [ChatRequest] = []
    func add(_ request: ChatRequest) { lock.withLock { requests.append(request) } }
    var all: [ChatRequest] { lock.withLock { requests } }
}

private let transcriptID = TranscriptID()

@MainActor
@Suite("Chat pictures: the conversation")
struct ChatPictureModelTests {
    private struct Rig {
        var services: AppServices
        var chat: ChatModel
        var seen: Seen
        var root: URL
    }

    private func make(
        _ route: AIRoute, consented: Bool = false, failure: IntelligenceError? = nil, keepHistory: Bool = true
    ) async -> Rig {
        let root = tempRoot()
        let seen = Seen()
        var scripted = ScriptedIntelligence()
        scripted.chosen = route
        scripted.failure = failure
        scripted.onAnswer = { seen.add($0) }
        var services = AppServices.preview()
        services.workspace = .inMemory(intelligence: scripted)
        services.workspace.chatPictures = ChatPictureStore(root: { root })
        await services.settings.set(keepHistory, for: SettingsKey.intelligenceKeepChat)
        if consented { await services.settings.set(AIImageConsent(provider: route.provider), for: AISettingsKey.imageConsent(route.provider)) }
        let chat = ChatModel(transcriptID: transcriptID, services: services)
        chat.chatRoute = route
        await chat.load()
        return Rig(services: services, chat: chat, seen: seen, root: root)
    }

    private func settle(_ chat: ChatModel) async { while chat.isAnswering { await Task.yield() } }

    private let sonnet = AIRoute(provider: .claudeAPI, model: "claude-sonnet-5-5")

    @Test func aPictureForACloudProviderWaitsForConsentAndNothingIsAskedBeforeIt() async {
        let rig = await make(sonnet)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.chat.attach(png(), kind: .screen, label: "Screen at 12:48")
        #expect(rig.chat.picture?.label == "Screen at 12:48" && rig.chat.picture?.mediaType == "image/jpeg")
        rig.chat.draft = "What is on screen?"
        rig.chat.send()
        #expect(rig.chat.pictureConsentFor == .claudeAPI)
        #expect(rig.seen.all.isEmpty && !rig.chat.isAnswering && rig.chat.draft == "What is on screen?")
        rig.chat.cancelPictureConsent()
        #expect(rig.chat.pictureConsentFor == nil && rig.chat.picture != nil && rig.seen.all.isEmpty)
    }

    @Test func allowingPicturesRecordsConsentForThatProviderAndSendsThePicture() async throws {
        let rig = await make(sonnet)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.chat.attach(png(), kind: .screen, label: "Screen at 12:48")
        rig.chat.draft = "What is on screen?"
        rig.chat.send()
        rig.chat.answerPictureConsent(allow: true)
        while rig.seen.all.isEmpty { await Task.yield() }
        await settle(rig.chat)
        let request = try #require(rig.seen.all.first)
        #expect(request.images.count == 1 && request.images[0].label == "Screen at 12:48")
        let stored = await rig.services.settings.value(for: AISettingsKey.imageConsent(.claudeAPI), as: AIImageConsent.self)
        #expect(stored?.provider == .claudeAPI)
        #expect(await rig.services.settings.value(for: AISettingsKey.imageConsent(.openAIAPI), as: AIImageConsent.self) == nil)
        #expect(rig.chat.picture == nil)
        // The picture is kept with the message and the bubble says where it went.
        let user = try #require(rig.chat.messages.first { $0.role == .user })
        let kept = try #require(rig.chat.pictureNotes[user.id])
        #expect(kept.sent && kept.delivery == .picture && kept.provider == .claudeAPI)
        #expect(await rig.chat.pictureData(of: user) != nil)
        #expect(IntelligenceCopy.pictureSentLabel(kept) == "Claude API · Sonnet 5.5 · picture sent to Anthropic")
        // The next question asks nothing again.
        rig.chat.attach(png(), kind: .slide, label: "Slide 2")
        rig.chat.draft = "And this?"
        rig.chat.send()
        #expect(rig.chat.pictureConsentFor == nil)
        await settle(rig.chat)
    }

    @Test func sendTextOnlyDropsThePictureAndSendsTheQuestion() async throws {
        let rig = await make(sonnet)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.chat.attach(png(), kind: .screen, label: "Screen")
        rig.chat.draft = "Hello?"
        rig.chat.send()
        rig.chat.answerPictureConsent(allow: false)
        while rig.seen.all.isEmpty { await Task.yield() }
        await settle(rig.chat)
        #expect(rig.seen.all[0].images.isEmpty && rig.chat.picture == nil && rig.chat.pictureNotes.isEmpty)
        #expect(await rig.services.settings.value(for: AISettingsKey.imageConsent(.claudeAPI), as: AIImageConsent.self) == nil)
    }

    @Test func aTextOnlyProviderAsksNothingAndTheChipSaysTextIsReadOnThisMac() async throws {
        for route in [AIRoute.apple, AIRoute(provider: .claudeCode), AIRoute(provider: .codex)] {
            let rig = await make(route)
            defer { try? FileManager.default.removeItem(at: rig.root) }
            rig.chat.attach(png(), kind: .slide, label: "Slide 3")
            rig.chat.draft = "What does this slide say?"
            rig.chat.send()
            #expect(rig.chat.pictureConsentFor == nil)
            await settle(rig.chat)
            let request = try #require(rig.seen.all.first)
            #expect(request.images.count == 1)
            let user = try #require(rig.chat.messages.first { $0.role == .user })
            let kept = try #require(rig.chat.pictureNotes[user.id])
            #expect(kept.delivery == .text && kept.sent)
            let label = IntelligenceCopy.pictureSentLabel(kept)
            #expect(label.contains("Text read from the screen") && label.contains(route.provider.isOnDevice ? "picture not sent" : "The picture stayed here"))
            #expect(IntelligenceCopy.pictureAdvice(route.provider)?.contains("not the picture") == !route.provider.isOnDevice)
        }
    }

    @Test func aFailureBeforeTheRequestStartedShowsThePictureAsNotSentAndRetryKeepsIt() async throws {
        let rig = await make(
            sonnet, consented: true, failure: .unavailable(.provider(.claudeAPI, .offline)))
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.chat.attach(png(), kind: .screen, label: "Screen at 1:00")
        rig.chat.draft = "What is on screen?"
        rig.chat.send()
        await settle(rig.chat)
        #expect(rig.chat.failure != nil)
        // Apple answers this one for once: the picture comes along as text to read on this Mac.
        rig.chat.retry(using: .apple)
        await settle(rig.chat)
        #expect(rig.seen.all.count == 2 && rig.seen.all[1].images.count == 1 && rig.seen.all[1].providerOverride == .apple)
        let user = try #require(rig.chat.messages.first { $0.role == .user })
        #expect(rig.chat.messages.filter { $0.role == .user }.count == 1)
        let kept = try #require(rig.chat.pictureNotes[user.id])
        #expect(kept.provider == .apple && kept.delivery == .text && kept.sent)
        let stored = await rig.services.workspace.chatPictures?.notes(for: transcriptID)[user.id]
        #expect(stored?.provider == .apple)
    }

    @Test func clearChatRemovesPicturesFilesAndNotes() async throws {
        let rig = await make(sonnet, consented: true)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.chat.attach(png(), kind: .screen, label: "Screen")
        rig.chat.draft = "Q"
        rig.chat.send()
        await settle(rig.chat)
        let user = try #require(rig.chat.messages.first { $0.role == .user })
        #expect(await rig.services.workspace.chatPictures?.data(of: user.id, in: transcriptID) != nil)
        await rig.chat.clear()
        #expect(rig.chat.pictureNotes.isEmpty && rig.chat.picture == nil)
        #expect(await rig.services.workspace.chatPictures?.data(of: user.id, in: transcriptID) == nil)
        #expect(await rig.services.workspace.chatPictures?.notes(for: transcriptID).isEmpty == true)
    }

    @Test func aConversationThatIsNotSavedKeepsNoPictureOnDisk() async throws {
        let rig = await make(sonnet, consented: true, keepHistory: false)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        // A page is showing the conversation.
        rig.services.workspace.sessions.retain(rig.chat, for: transcriptID)
        rig.chat.attach(png(), kind: .screen, label: "Screen")
        rig.chat.draft = "Q"
        rig.chat.send()
        await settle(rig.chat)
        let user = try #require(rig.chat.messages.first { $0.role == .user })
        #expect(await rig.services.workspace.chatPictures?.notes(for: transcriptID).isEmpty == true)
        #expect(await rig.chat.pictureData(of: user) != nil)
    }

    @Test func aReloadedConversationShowsTheStoredNotesAndARemovedPictureReadsAsRemoved() async throws {
        let rig = await make(sonnet, consented: true)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.chat.attach(png(), kind: .screen, label: "Screen")
        rig.chat.draft = "Q"
        rig.chat.send()
        await settle(rig.chat)
        let user = try #require(rig.chat.messages.first { $0.role == .user })
        let again = ChatModel(transcriptID: transcriptID, services: rig.services)
        await again.load()
        #expect(again.pictureNotes[user.id]?.provider == .claudeAPI)
        try? FileManager.default.removeItem(at: ChatPictureStore.folder(in: rig.root, of: transcriptID))
        #expect(await again.pictureData(of: user) == nil)
    }

    @Test func aPictureThatCannotBeReadIsNotAttachedAndSaysSo() async {
        let rig = await make(sonnet)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.chat.attach(Data("nope".utf8), kind: .screen, label: "Screen")
        #expect(rig.chat.picture == nil && rig.chat.pictureNotice != nil)
        rig.chat.attach(png(), kind: .screen, label: "Screen")
        #expect(rig.chat.pictureNotice == nil)
        rig.chat.removePicture()
        #expect(rig.chat.picture == nil)
    }
}

@MainActor
@Suite("Chat pictures: what can be attached")
struct ChatPictureSourceTests {
    private func make(live: Bool = true) -> WorkspaceModel {
        var services = AppServices.preview()
        services.workspace = .inMemory(intelligence: ScriptedIntelligence())
        return WorkspaceModel(transcriptID: transcriptID, services: services)
    }

    @Test func withNoVideoAndNoDeckAttachingIsDisabledWithAReasonInWords() {
        let workspace = make()
        #expect(workspace.attachDisabledReason == "This recording has no video. Add slides to attach one.")
        #expect(workspace.screenUnavailableReason() != nil)
    }

    @Test func aHostWithVideoEnablesTheScreenAndItsFrameBecomesTheLabelledPicture() async throws {
        let workspace = make()
        workspace.screenUnavailableReason = { nil }
        workspace.screenFrame = { png() }
        workspace.currentTime = { 768 }
        #expect(workspace.attachDisabledReason == nil)
        await workspace.attachScreen()
        #expect(workspace.chat.picture?.label == "Frame at 12:48")
    }

    @Test func aFrameThatIsNotThereYetIsSaidInWordsAndNothingIsAttached() async {
        let workspace = make()
        workspace.screenUnavailableReason = { nil }
        workspace.screenFrame = { nil }
        await workspace.attachScreen()
        #expect(workspace.chat.picture == nil && workspace.chat.pictureNotice == "The video has no picture yet. Try again in a moment.")
    }

    @Test func aScreenThatIsUnavailableIsNeverRequestedFromTheHost() async {
        let workspace = make()
        let asked = Seen()
        workspace.screenUnavailableReason = { "Video is off for this meeting." }
        workspace.screenFrame = {
            asked.add(ChatRequest(transcriptID: transcriptID, question: "", scope: .everything))
            return png()
        }
        await workspace.attachScreen()
        #expect(asked.all.isEmpty && workspace.chat.picture == nil && workspace.chat.pictureNotice == "Video is off for this meeting.")
    }
}

@Suite("Chat pictures: wording")
struct ChatPictureWordingTests {
    @Test func theChipSaysWhereThePictureOrItsTextGoes() {
        #expect(IntelligenceCopy.pictureDestination(.claudeAPI) == "This picture goes to Anthropic")
        #expect(IntelligenceCopy.pictureDestination(.openAIAPI) == "This picture goes to OpenAI")
        #expect(IntelligenceCopy.pictureDestination(.apple) == "Text read from the screen · stays on this Mac")
        #expect(IntelligenceCopy.pictureDestination(.claudeCode) == "Text read from the screen goes to Anthropic · the picture stays here")
        #expect(IntelligenceCopy.pictureAdvice(.claudeAPI) == nil)
    }

    @Test func aPictureThatWasNotSentSaysSo() {
        #expect(IntelligenceCopy.pictureSentLabel(note(.claudeAPI, sent: false)) == "Screen at 12:48 · not sent")
    }

    @Test func theFailureForMissingPictureConsentOffersSettingsAndAppleAndNeverSwitchesBySelf() {
        let error = IntelligenceError.unavailable(.provider(.claudeAPI, .imageConsentNeeded))
        let failure = AIFailure.describing(error, route: nil, appleCanTakeOver: true, purpose: .chat)
        #expect(failure.actions == [.openSettings, .useApple] && failure.title.contains("Pictures have not been allowed"))
    }
}
