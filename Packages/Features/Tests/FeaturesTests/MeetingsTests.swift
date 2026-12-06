import AppCore
import SwiftUI
import DesignSystem
import AppKit
import FeatureLive
@testable import FeatureMeetings
import FeatureSettings
import FeatureSupport
import Foundation
import Testing
import os

// MARK: - Fakes

final class FakeCapture: MeetingCapturing {
    private let lock = OSAllocatedUnfairLock<[(MeetingApp, MeetingCaptureMode)]>(initialState: [])
    private let stateBus = Broadcaster<MeetingCaptureState>()
    private let lineBus = Broadcaster<[CaptionLine]>()
    let stateSubscriptions = SubscriptionCount()
    let lineSubscriptions = SubscriptionCount()
    let failure: AppError?
    let transcriptID: TranscriptID? = TranscriptID()
    init(failure: AppError? = nil) { self.failure = failure }
    var starts: [(MeetingApp, MeetingCaptureMode)] { lock.withLock { $0 } }
    /// Set to keep `start` suspended until it returns false.
    let holding = OSAllocatedUnfairLock(initialState: false)
    private let targetLock = OSAllocatedUnfairLock<[String?]>(initialState: [])
    /// The source passed with each start (nil when none was chosen).
    var targets: [String?] { targetLock.withLock { $0 } }

    let connectionLog = OSAllocatedUnfairLock<[String]>(initialState: [])
    func connectionLost(reason: ConnectionLossReason) async { connectionLog.withLock { $0.append("lost:\(reason.rawValue)") } }
    func connectionResumed() async { connectionLog.withLock { $0.append("resumed") } }

    func start(app: MeetingApp, mode: MeetingCaptureMode, targetBundleID: String?) async throws {
        targetLock.withLock { $0.append(targetBundleID) }
        try await start(app: app, mode: mode)
    }

    func start(app: MeetingApp, mode: MeetingCaptureMode) async throws {
        if let failure { throw failure }
        while holding.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        lock.withLock { $0.append((app, mode)) }
        stateBus.send(.capturing(app, mode: mode, since: Date()))
    }
    func stop() async -> TranscriptID? {
        stops.withLock { $0 += 1 }
        stateBus.send(.idle)
        return transcriptID
    }
    func state() -> AsyncStream<MeetingCaptureState> {
        stateSubscriptions.hit()
        return stateBus.stream(initial: .idle)
    }
    func lines() -> AsyncStream<[CaptionLine]> {
        lineSubscriptions.hit()
        return lineBus.stream(initial: [])
    }
    func emit(_ lines: [CaptionLine]) { lineBus.send(lines) }
    func emit(_ state: MeetingCaptureState) { stateBus.send(state) }
    private let noticeBus = Broadcaster<[String]>()
    let noticeSubscriptions = SubscriptionCount()
    func notices() -> AsyncStream<[String]> {
        let stream = noticeBus.stream()
        noticeSubscriptions.hit()
        return stream
    }
    func report(_ notices: [String]) { noticeBus.send(notices) }
    private let ownsLive = OSAllocatedUnfairLock(initialState: false)
    let stops = OSAllocatedUnfairLock(initialState: 0)
    var stopCount: Int { stops.withLock { $0 } }
    func setOwnsLive(_ value: Bool) { ownsLive.withLock { $0 = value } }
    func ownsLiveSession() async -> Bool { ownsLive.withLock { $0 } }
}

final class FakePrompter: MeetingPromptPresenting {
    private struct Log {
        var presented: [MeetingPrompt] = []
        var withdrawn: [MeetingApp] = []
        var reminders: [MeetingApp] = []
    }
    private let log = OSAllocatedUnfairLock(initialState: Log())
    private let bus = Broadcaster<MeetingPromptResponse>()
    let responseSubscriptions = SubscriptionCount()
    var presented: [MeetingPrompt] { log.withLock { $0.presented } }
    var withdrawn: [MeetingApp] { log.withLock { $0.withdrawn } }
    var reminders: [MeetingApp] { log.withLock { $0.reminders } }

    func present(_ prompt: MeetingPrompt) async { log.withLock { $0.presented.append(prompt) } }
    func withdraw(app: MeetingApp) async { log.withLock { $0.withdrawn.append(app) } }
    func remindConsent(app: MeetingApp) async { log.withLock { $0.reminders.append(app) } }
    let connectionNotices = OSAllocatedUnfairLock<[String]>(initialState: [])
    func announceConnectionLost(app: MeetingApp, minutes: Int) async { connectionNotices.withLock { $0.append("lost:\(minutes)") } }
    func announceResumed(app: MeetingApp, seconds: Int) async { connectionNotices.withLock { $0.append("resumed:\(seconds)") } }
    func responses() -> AsyncStream<MeetingPromptResponse> {
        responseSubscriptions.hit()
        return bus.stream()
    }
    func respond(_ response: MeetingPromptResponse) { bus.send(response) }
}

final class BroadcastDetector: MeetingDetector {
    let bus = Broadcaster<MeetingEvent>()
    let subscriptions = SubscriptionCount()
    func events() -> AsyncStream<MeetingEvent> {
        subscriptions.hit()
        return bus.stream()
    }
}

@MainActor
private func make(
    store: InMemorySettingsStore = InMemorySettingsStore(), capture: FakeCapture? = FakeCapture(),
    prompter: FakePrompter? = FakePrompter(), detector: (any MeetingDetector)? = nil, meetings: [Meeting] = [],
    transcripts: [Transcript] = [], scanner: (any MeetingScanning)? = nil
) -> (MeetingsModel, FakeCapture?, FakePrompter?, InMemorySettingsStore) {
    var services = AppServices.preview(transcripts: transcripts, meetings: meetings)
    services.settings = store
    services.meetingCapture = capture
    services.meetingPrompts = prompter
    if let detector { services.meetingDetector = detector }
    services.meetingScanner = scanner
    return (MeetingsModel(services: services), capture, prompter, store)
}

private func started(_ app: MeetingApp = .zoom) -> MeetingEvent { .started(app, at: Date(timeIntervalSince1970: 1_700_000_000)) }
private func ended(_ app: MeetingApp = .zoom) -> MeetingEvent { .ended(app, at: Date(timeIntervalSince1970: 1_700_003_600)) }

/// Barrier: the follow loops of `model.start()` have subscribed to every fake source (the buses do not replay, so
/// anything emitted earlier would be lost). Replaces a fixed sleep that was not enough under load.
@MainActor
private func following(
    capture: FakeCapture?, prompter: FakePrompter?, detector: BroadcastDetector? = nil
) async -> Bool {
    await eventually {
        (capture.map { $0.stateSubscriptions.value > 0 && $0.lineSubscriptions.value > 0 } ?? true)
            && (prompter.map { $0.responseSubscriptions.value > 0 } ?? true)
            && (detector.map { $0.subscriptions.value > 0 } ?? true)
    }
}

// MARK: - Prompt policy (pure)

@Suite struct MeetingPromptPolicyTests {
    @Test func defaultPolicyAsksFirst() {  // MTG-AC-03
        for app in MeetingApp.allCases {
            let policy = MeetingPolicy(app: app)
            #expect(policy.behavior == .askFirst)
            #expect(MeetingPromptPolicy.decide(policy: policy, hour: 12) == .prompt)
        }
    }

    @Test func doNothingNeverPrompts() {
        #expect(MeetingPromptPolicy.decide(policy: MeetingPolicy(app: .zoom, behavior: .doNothing), hour: 12) == .none)
    }

    @Test func automaticBehavioursStartWithoutPrompt() {  // MTG-AC-05
        #expect(MeetingPromptPolicy.decide(policy: MeetingPolicy(app: .zoom, behavior: .autoTranscribe), hour: 12) == .auto(record: false))
        #expect(
            MeetingPromptPolicy.decide(policy: MeetingPolicy(app: .teams, behavior: .autoTranscribeAndRecord), hour: 12)
                == .auto(record: true))
    }

    @Test func quietHoursFallBackToPromptNotSilence() {  // MTG-AC-06
        let policy = MeetingPolicy(app: .zoom, behavior: .autoTranscribeAndRecord, quietHours: 22...24)
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 22) == .prompt)
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 23.5) == .prompt)
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 21.99) == .auto(record: true))
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 0) == .auto(record: true))
    }

    @Test func quietHoursUpperBoundIsExclusive() {
        let policy = MeetingPolicy(app: .zoom, behavior: .autoTranscribe, quietHours: 9...17)
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 9) == .prompt)
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 16.99) == .prompt)
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 17) == .auto(record: false))
    }

    @Test func keywordExclusionFallsBackToPrompt() {  // MTG-AC-06
        let policy = MeetingPolicy(app: .teams, behavior: .autoTranscribe, excludedKeywords: ["1:1", "Therapy", " "])
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 12, title: "Weekly 1:1 with Sam") == .prompt)
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 12, title: "therapy session") == .prompt)
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 12, title: "Design review") == .auto(record: false))
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 12, title: nil) == .auto(record: false))
    }

    @Test func askFirstIgnoresExclusions() {
        let policy = MeetingPolicy(app: .zoom, behavior: .askFirst, quietHours: 0...24, excludedKeywords: ["x"])
        #expect(MeetingPromptPolicy.decide(policy: policy, hour: 3, title: "x") == .prompt)
    }

    @Test func notificationActionsMapToPolicyChanges() {
        #expect(MeetingPromptPolicy.behavior(after: .alwaysForApp) == .autoTranscribe)  // never auto-record
        #expect(MeetingPromptPolicy.behavior(after: .neverForApp) == .doNothing)
        #expect(MeetingPromptPolicy.behavior(after: .record) == nil)
        #expect(MeetingPromptPolicy.behavior(after: .transcribeOnly) == nil)
        #expect(MeetingPromptPolicy.behavior(after: .ignoreThisMeeting) == nil)
    }

    @Test func actionIdentifiersAreUniqueAndRoundTrip() {  // MTG-AC-04
        let ids = MeetingPromptAction.allCases.map(\.identifier)
        #expect(Set(ids).count == ids.count)
        for action in MeetingPromptAction.allCases { #expect(MeetingPromptAction(identifier: action.identifier) == action) }
        #expect(MeetingPromptAction(identifier: "com.apple.UNNotificationDefaultActionIdentifier") == nil)
        #expect(MeetingPromptAction.record.title(for: .zoom) == "Record")
        #expect(MeetingPromptAction.transcribeOnly.title(for: .zoom) == "Transcribe only")
        #expect(MeetingPromptAction.ignoreThisMeeting.title(for: .zoom) == "Ignore this meeting")
        #expect(MeetingPromptAction.alwaysForApp.title(for: .teams).contains("Teams"))
        #expect(MeetingPrompt(app: .zoom, startedAt: Date()).title == "Zoom meeting detected")
        #expect(MeetingPrompt.identifier(for: .zoom) != MeetingPrompt.identifier(for: .teams))
    }

    @Test func hourOfDateUsesFractionalLocalTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = Date(timeIntervalSince1970: 22 * 3600 + 30 * 60)
        #expect(MeetingPromptPolicy.hour(of: date, calendar: calendar) == 22.5)
    }
}

// MARK: - Live speaker display

@Suite struct LiveSpeakerDisplayTests {
    @Test func micIsYouAndNotProvisional() {  // MTG-AC-13
        let display = LiveSpeakerDisplay(line: CaptionLine(text: "hi", speakerLabel: "You", isVolatile: false))
        #expect(display.kind == .you && display.name == "You" && !display.isProvisional && display.slot == 0)
    }

    @Test func remoteSlotsAreProvisionalSpeakerN() {  // DIA-AC-03
        let display = LiveSpeakerDisplay(line: CaptionLine(text: "hi", speakerSlot: 1, isVolatile: true))
        #expect(display.kind == .remote && display.name == "Speaker 2" && display.isProvisional && display.slot == 2)
    }

    @Test func slotsBeyondTheLimitShowMoreSpeakers() {  // DIA-AC-04
        let at = LiveSpeakerDisplay(line: CaptionLine(text: "x", speakerSlot: maxLiveSpeakers - 1, isVolatile: false))
        #expect(at.kind == .remote)
        let over = LiveSpeakerDisplay(line: CaptionLine(text: "x", speakerSlot: maxLiveSpeakers, isVolatile: false))
        #expect(over.kind == .overflow && over.name == "More speakers" && over.isProvisional)
    }

    @Test func linesWithoutSpeakerInfoShowNoChip() {
        #expect(!LiveSpeakerDisplay(line: CaptionLine(text: "x", isVolatile: true)).isVisible)
    }
}

// MARK: - Consent

@Suite @MainActor struct MeetingConsentTests {
    @Test func noticeIsPendingUntilAcknowledgedThenNeverAgain() async {  // MTG-AC-11
        let store = InMemorySettingsStore()
        let first = MeetingConsentModel(store: store)
        await first.load()
        #expect(first.isPending)
        await first.acknowledge()
        #expect(!first.isPending)
        let second = MeetingConsentModel(store: store)  // a new model, e.g. next launch
        await second.load()
        #expect(!second.isPending)
    }

    @Test func settingsToggleAndNoticeShareOneFlag() async {
        let store = InMemorySettingsStore()
        let settings = MeetingsSettingsModel(store: store)
        await settings.load()
        #expect(settings.consentNotice.value)  // default: still to be shown
        let consent = MeetingConsentModel(store: store)
        await consent.acknowledge()
        let reloaded = MeetingsSettingsModel(store: store)
        await reloaded.load()
        #expect(!reloaded.consentNotice.value)
    }

    @Test func recordShowsNoticeFirstThenStartsOnceAcknowledged() async {
        let (model, capture, _, _) = make()
        await model.consent.load()
        await model.startCapture(.zoom, mode: .transcribeAndRecord)
        #expect(capture?.starts.isEmpty == true)
        #expect(model.pendingRecording == PendingRecording(app: .zoom, mode: .transcribeAndRecord))
        await model.confirmConsent()
        #expect(model.pendingRecording == nil)
        #expect(capture?.starts.count == 1 && capture?.starts.first?.1 == .transcribeAndRecord)
    }

    @Test func cancellingTheNoticeStartsNothingAndKeepsItPending() async {
        let (model, capture, _, _) = make()
        await model.startCapture(.zoom, mode: .transcribeAndRecord)
        model.cancelConsent()
        #expect(model.pendingRecording == nil && capture?.starts.isEmpty == true && model.consent.isPending)
    }

    @Test func noticeIsShownOnceAcrossModelInstances() async {
        let store = InMemorySettingsStore()
        let (first, firstCapture, _, _) = make(store: store)
        await first.startCapture(.zoom, mode: .transcribeAndRecord)
        await first.confirmConsent()
        #expect(firstCapture?.starts.count == 1)

        let (second, secondCapture, _, _) = make(store: store)
        await second.startCapture(.teams, mode: .transcribeAndRecord)
        #expect(second.pendingRecording == nil)  // no second notice
        #expect(secondCapture?.starts.count == 1)
    }

    @Test func transcribeOnlyNeverNeedsConsent() async {
        let (model, capture, _, _) = make()
        await model.startCapture(.zoom, mode: .transcribeOnly)
        #expect(model.pendingRecording == nil)
        #expect(capture?.starts.first?.1 == .transcribeOnly)
        #expect(model.consent.isPending)  // untouched
    }

    @Test func automaticRecordingRemindsOnceWithoutBlocking() async {  // MTG-AC-05
        let store = InMemorySettingsStore()
        await store.set(MeetingPolicy(app: .zoom, behavior: .autoTranscribeAndRecord), for: SettingsKey.meetingPolicy("zoom"))
        let (model, capture, prompter, _) = make(store: store)
        model.start()
        defer { model.stopFollowing() }
        #expect(await following(capture: capture, prompter: prompter))
        await model.handle(started(.zoom))
        #expect(capture?.starts.count == 1 && capture?.starts.first?.1 == .transcribeAndRecord)
        #expect(prompter?.reminders == [.zoom])
        #expect(prompter?.presented.isEmpty == true)  // started without prompting
        #expect(model.consentReminder == .zoom)
        // Next automatic meeting: no second reminder.
        #expect(await eventually { model.isRecording })
        await model.stopCapture()
        await model.handle(ended(.zoom))
        await model.handle(started(.zoom))
        #expect(capture?.starts.count == 2)
        #expect(prompter?.reminders == [.zoom])
    }
}

// MARK: - Detection and notification responses

@Suite @MainActor struct MeetingDetectionTests {
    @Test func askFirstShowsBannerAndNotificationOnce() async {  // MTG-AC-04
        let (model, capture, prompter, _) = make()
        await model.handle(started(.zoom))
        #expect(model.bannerDetections.map(\.app) == [.zoom])
        #expect(prompter?.presented.map(\.app) == [.zoom])
        await model.handle(started(.zoom))  // repeated started must not double-notify
        #expect(prompter?.presented.count == 1)
        #expect(capture?.starts.isEmpty == true)
    }

    @Test func doNothingShowsNoPromptAndNoBanner() async {
        let store = InMemorySettingsStore()
        await store.set(MeetingPolicy(app: .zoom, behavior: .doNothing), for: SettingsKey.meetingPolicy("zoom"))
        let (model, capture, prompter, _) = make(store: store)
        await model.handle(started(.zoom))
        #expect(model.bannerDetections.isEmpty && prompter?.presented.isEmpty == true && capture?.starts.isEmpty == true)
    }

    @Test func autoTranscribeStartsWithoutPrompting() async {
        let store = InMemorySettingsStore()
        await store.set(MeetingPolicy(app: .teams, behavior: .autoTranscribe), for: SettingsKey.meetingPolicy("teams"))
        let (model, capture, prompter, _) = make(store: store)
        await model.handle(started(.teams))
        #expect(capture?.starts.first?.0 == .teams && capture?.starts.first?.1 == .transcribeOnly)
        #expect(prompter?.presented.isEmpty == true)
    }

    @Test func autoRecordInQuietHoursFallsBackToAsking() async {  // MTG-AC-06
        let store = InMemorySettingsStore()
        await store.set(
            MeetingPolicy(app: .zoom, behavior: .autoTranscribeAndRecord, quietHours: 0...24), for: SettingsKey.meetingPolicy("zoom"))
        let (model, capture, prompter, _) = make(store: store)
        await model.handle(started(.zoom))
        #expect(capture?.starts.isEmpty == true)
        #expect(prompter?.presented.count == 1)
        #expect(model.bannerDetections.count == 1)
    }

    @Test func endingOneAppKeepsTheOthersDetection() async {
        let (model, _, prompter, _) = make()
        await model.handle(started(.zoom))
        await model.handle(started(.teams))
        await model.handle(ended(.teams))
        #expect(model.bannerDetections.map(\.app) == [.zoom])
        #expect(prompter?.withdrawn == [.teams])
    }

    @Test func endingWithdrawsTheNotificationAndClearsIgnoreSoTheNextMeetingPromptsAgain() async {
        let (model, _, prompter, _) = make()
        await model.handle(started(.zoom))
        await model.handle(MeetingPromptResponse(app: .zoom, action: .ignoreThisMeeting))
        #expect(model.bannerDetections.isEmpty)
        await model.handle(started(.zoom))  // same meeting reported again: still ignored
        #expect(prompter?.presented.count == 1)
        await model.handle(ended(.zoom))
        await model.handle(.started(.zoom, at: Date(timeIntervalSince1970: 1_700_000_000 + 3_600 + 6 * 60)))  // a new meeting
        #expect(prompter?.presented.count == 2)
        #expect(model.bannerDetections.count == 1)
    }

    @Test func aCallDetectedAgainRightAfterBeingIgnoredDoesNotPromptAgain() async {
        let (model, _, prompter, _) = make()
        await model.handle(started(.zoom))
        await model.handle(MeetingPromptResponse(app: .zoom, action: .ignoreThisMeeting))
        await model.handle(ended(.zoom))  // a listen-only call fell silent past the end grace
        await model.handle(.started(.zoom, at: Date(timeIntervalSince1970: 1_700_000_000 + 3_600 + 60)))  // and resumed
        #expect(prompter?.presented.count == 1, "the ignored call must not prompt again within the quiet period")
        #expect(model.bannerDetections.isEmpty)
    }

    @Test func recordActionStartsRecordingAfterConsent() async {
        let (model, capture, _, _) = make()
        await model.handle(started(.zoom))
        await model.handle(MeetingPromptResponse(app: .zoom, action: .record))
        #expect(model.pendingRecording?.app == .zoom && capture?.starts.isEmpty == true)
        await model.confirmConsent()
        #expect(capture?.starts.first?.1 == .transcribeAndRecord)
    }

    @Test func transcribeOnlyActionStartsTranscribeOnly() async {
        let (model, capture, prompter, _) = make()
        await model.handle(started(.teams))
        await model.handle(MeetingPromptResponse(app: .teams, action: .transcribeOnly))
        #expect(capture?.starts.first?.0 == .teams && capture?.starts.first?.1 == .transcribeOnly)
        #expect(prompter?.withdrawn.contains(.teams) == true)
        #expect(model.bannerDetections.isEmpty)
    }

    @Test func ignoreThisMeetingDoesNotChangePolicy() async {
        let (model, capture, _, store) = make()
        await model.handle(started(.zoom))
        await model.handle(MeetingPromptResponse(app: .zoom, action: .ignoreThisMeeting))
        #expect(capture?.starts.isEmpty == true)
        #expect(await store.value(for: SettingsKey.meetingPolicy("zoom"), as: MeetingPolicy.self) == nil)
    }

    @Test func alwaysActionSetsAutoTranscribeNotAutoRecord() async {
        let (model, capture, _, store) = make()
        await model.handle(started(.zoom))
        await model.handle(MeetingPromptResponse(app: .zoom, action: .alwaysForApp))
        let stored = await store.value(for: SettingsKey.meetingPolicy("zoom"), as: MeetingPolicy.self)
        #expect(stored?.behavior == .autoTranscribe)
        #expect(capture?.starts.first?.1 == .transcribeOnly)
    }

    @Test func neverActionWritesPolicyThatSettingsSees() async {
        let (model, capture, _, store) = make()
        await model.handle(started(.teams))
        await model.handle(MeetingPromptResponse(app: .teams, action: .neverForApp))
        #expect(capture?.starts.isEmpty == true && model.bannerDetections.isEmpty)
        let settings = MeetingsSettingsModel(store: store)
        await settings.load()
        #expect(settings.policy(for: .teams).behavior == .doNothing)
        #expect(settings.policy(for: .zoom).behavior == .askFirst)
        // The next Teams meeting is silent.
        await model.handle(ended(.teams))
        await model.handle(started(.teams))
        #expect(model.bannerDetections.isEmpty)
    }

    @Test func tappingTheNotificationBringsMeetingsForward() async {
        let (model, _, _, _) = make()
        var navigated = 0
        model.navigate = { navigated += 1 }
        await model.handle(MeetingPromptResponse(app: .zoom, action: nil))
        #expect(navigated == 1)
    }

    @Test func toggleAutoRecordFlipsPolicyAndShowsState() async {  // MTG-AC-17
        let (model, _, _, _) = make()
        await model.toggleAutoRecord(for: .zoom)
        #expect(model.policy(for: .zoom).behavior == .autoTranscribeAndRecord)
        await model.toggleAutoRecord(for: .zoom)
        #expect(model.policy(for: .zoom).behavior == .askFirst)
    }
}

// MARK: - Capture control

@Suite @MainActor struct MeetingCaptureTests {
    @Test func captureStateAndLinesAreFollowedWhileRunning() async {
        let detector = BroadcastDetector()
        let (model, capture, _, _) = make(detector: detector)
        model.start()
        defer { model.stopFollowing() }
        #expect(await following(capture: capture, prompter: nil, detector: detector))
        detector.bus.send(started(.zoom))
        #expect(await eventually { model.detections[.zoom] != nil })
        await model.startCapture(.zoom, mode: .transcribeOnly)
        #expect(await eventually { model.currentMeeting?.phase != .detected && model.captureState.isActive })
        capture?.emit([CaptionLine(text: "hello", speakerLabel: "You", isVolatile: false)])
        #expect(await eventually { model.lines.count == 1 })
        #expect(model.bannerDetections.isEmpty)
    }

    @Test func oneCallIsListedOnceAcrossTheBannerTheCardAndTheScan() async {
        let detector = BroadcastDetector()
        let meet = LiveMeetingCandidate(id: "meet.chrome", app: .meet, label: "Google Meet in Chrome", detail: "", targetBundleID: "com.google.Chrome")
        let zoom = LiveMeetingCandidate(id: "zoom", app: .zoom, label: "Zoom", detail: "")
        let scanner = FakeScanner(MeetingScanResult(candidates: [meet, zoom]))
        let (model, capture, prompter, _) = make(detector: detector, scanner: scanner)
        model.start()
        defer { model.stopFollowing() }
        #expect(await following(capture: capture, prompter: prompter, detector: detector))
        detector.bus.send(started(.meet))
        #expect(await eventually { model.bannerDetections.map(\.app) == [.meet] })
        // Meet is already announced by its banner: no second card, and no scan row for it. Zoom is not announced yet.
        #expect(model.currentMeeting == nil)
        #expect(model.availableNow.map(\.app) == [.zoom])
        #expect(model.available.count == 2)
    }

    @Test func promptResponsesAreHandledWithoutTheViewBeingOnScreen() async {
        let detector = BroadcastDetector()
        let (model, capture, prompter, _) = make(detector: detector)
        model.start()
        defer { model.stopFollowing() }
        #expect(await following(capture: capture, prompter: prompter, detector: detector))
        detector.bus.send(started(.zoom))
        #expect(await eventually { prompter?.presented.count == 1 })
        prompter?.respond(MeetingPromptResponse(app: .zoom, action: .transcribeOnly))
        #expect(await eventually { capture?.starts.count == 1 })
    }

    @Test func stopCaptureReturnsTheTranscriptAndClears() async {
        let (model, capture, _, _) = make()
        model.start()
        defer { model.stopFollowing() }
        #expect(await following(capture: capture, prompter: nil))
        await model.startCapture(.zoom, mode: .transcribeOnly)
        #expect(await eventually { if case .capturing = model.captureState { true } else { false } })
        await model.stopCapture()
        #expect(model.finishedTranscriptID == capture?.transcriptID)
        #expect(model.captureState == .idle)
    }

    @Test func failureToStartIsReportedInline() async {
        let capture = FakeCapture(failure: .cancelled)
        let (model, _, _, _) = make(capture: capture)
        await model.startCapture(.zoom, mode: .transcribeOnly)
        #expect(model.actionError != nil)
        if case .failed = model.captureState {} else { Issue.record("expected failed state") }
        model.dismissError()
        #expect(model.actionError == nil && model.captureState == .idle)
    }

    @Test func onlyOneCaptureAtATime() async {
        let (model, capture, _, _) = make()
        await model.startCapture(.zoom, mode: .transcribeOnly)
        await model.startCapture(.teams, mode: .transcribeOnly)
        #expect(capture?.starts.count == 1)
    }

    @Test func recordingWithoutTheRecorderExplainsInsteadOfFailingSilently() async {
        let store = InMemorySettingsStore()
        await store.set(false, for: SettingsKey.meetingConsentNotice)
        let (model, _, _, _) = make(store: store, capture: nil)
        await model.startCapture(.zoom, mode: .transcribeAndRecord)
        #expect(model.actionError != nil && model.captureState == .idle)
    }

    @Test func transcribeOnlyFallsBackToLiveSessionWhenNoRecorderIsWired() async {
        let (model, _, _, _) = make(capture: nil)
        await model.startCapture(.zoom, mode: .transcribeOnly)
        if case .capturing(.zoom, .transcribeOnly, _) = model.captureState {} else { Issue.record("expected capturing") }
        await model.stopCapture()
        #expect(model.captureState == .idle)
    }
}

// MARK: - List

@Suite @MainActor struct MeetingsListTests {
    @Test func rowsCombineMeetingTranscriptAndRecording() async {  // MTG-AC-18
        let speakers = [Speaker(name: "You", colorHex: "#000000"), Speaker(name: "Speaker 1", colorHex: "#111111")]
        let transcript = Transcript(title: "Weekly product sync", source: .meeting, speakers: speakers)
        let recorded = Meeting(
            app: .zoom, startedAt: Date(timeIntervalSince1970: 2_000), endedAt: Date(timeIntervalSince1970: 2_600),
            transcriptID: transcript.id,
            recording: Recording(
                tracks: [
                    RecordingTrack(role: .mic, relativePath: "m.m4a"), RecordingTrack(role: .remote, relativePath: "r.m4a"),
                    RecordingTrack(role: .video, relativePath: "v.mov"),
                ], duration: 540))
        let plain = Meeting(app: .teams, startedAt: Date(timeIntervalSince1970: 1_000), endedAt: Date(timeIntervalSince1970: 1_300))
        let (model, _, _, _) = make(meetings: [plain, recorded], transcripts: [transcript])
        await model.load()
        #expect(model.rows.map(\.meeting.app) == [.zoom, .teams])  // newest first
        let first = model.rows[0]
        #expect(first.title == "Weekly product sync" && first.speakerCount == 2)
        #expect(first.capturesDescription == "Mic + system audio, video" && first.isRecorded && first.duration == 540)
        let second = model.rows[1]
        #expect(second.title == "Microsoft Teams meeting" && second.capturesDescription == "Transcript only" && second.duration == 300)
        #expect(!model.isLoading)
    }

    @Test func policyChipsReflectStoredBehaviour() async {
        let store = InMemorySettingsStore()
        await store.set(MeetingPolicy(app: .teams, behavior: .autoTranscribeAndRecord), for: SettingsKey.meetingPolicy("teams"))
        let (model, _, _, _) = make(store: store)
        await model.load()
        #expect(model.policy(for: .zoom).behavior == .askFirst)
        #expect(model.policy(for: .teams).behavior == .autoTranscribeAndRecord)
        #expect(MeetingBehavior.askFirst.title == "Ask first" && MeetingApp.teams.title == "Microsoft Teams")
    }
}

// MARK: - Auto-stop (MTG-AC-07)

/// A countdown the test finishes by hand.
private final class ManualSleep: Sendable {
    private let waiting = OSAllocatedUnfairLock<[CheckedContinuation<Void, Never>]>(initialState: [])
    var count: Int { waiting.withLock { $0.count } }
    func sleep() async throws {
        await withCheckedContinuation { continuation in waiting.withLock { $0.append(continuation) } }
        try Task.checkCancellation()
    }
    func fire() {
        let all = waiting.withLock { list in
            let all = list
            list = []
            return all
        }
        for continuation in all { continuation.resume() }
    }
}

@Suite @MainActor struct MeetingAutoStopTests {
    private func rig() async -> (MeetingsModel, FakeCapture, FakePrompter, ManualSleep) {
        let capture = FakeCapture()
        let prompter = FakePrompter()
        let sleep = ManualSleep()
        var services = AppServices.preview()
        services.settings = InMemorySettingsStore()
        services.meetingCapture = capture
        services.meetingPrompts = prompter
        let model = MeetingsModel(services: services, sleep: { _ in try await sleep.sleep() })
        model.start()
        _ = await following(capture: capture, prompter: prompter)
        return (model, capture, prompter, sleep)
    }

    private func capturing(_ model: MeetingsModel, _ app: MeetingApp = .zoom) async {
        await model.handle(started(app))
        await model.startCapture(app, mode: .transcribeOnly)
        _ = await eventually { if case .capturing = model.captureState { true } else { false } }
    }

    @Test func endedMeetingStopsAfterTheCountdown() async {
        let (model, _, _, sleep) = await rig()
        await capturing(model)
        await model.handle(ended())
        #expect(model.ending?.app == .zoom)
        #expect(await eventually { sleep.count == 1 })
        sleep.fire()
        #expect(await eventually { model.captureState == .idle })
        #expect(model.finishedTranscriptID != nil)
        #expect(model.ending == nil)
    }

    @Test func keepRecordingCancelsAndStaysOffForThatCapture() async {
        let (model, _, _, sleep) = await rig()
        await capturing(model)
        await model.handle(ended())
        #expect(await eventually { sleep.count == 1 })
        await model.handle(MeetingPromptResponse(app: .zoom, action: .keepRecording))
        sleep.fire()
        await model.handle(started())
        await model.handle(ended())
        #expect(model.ending == nil)
        #expect(model.captureState.isActive)
        #expect(model.finishedTranscriptID == nil)
    }

    @Test func callComingBackCancelsTheCountdownWithoutAskingAgain() async {
        let (model, _, prompter, sleep) = await rig()
        await capturing(model)
        let prompts = prompter.presented.count
        await model.handle(ended())
        #expect(await eventually { sleep.count == 1 })
        await model.handle(started())
        sleep.fire()
        #expect(model.ending == nil)
        #expect(model.captureState.isActive)
        #expect(prompter.presented.count == prompts)
    }

    @Test func anEndDuringStartIsKeptWhenAnotherAppIsDetected() async {
        let (model, capture, _, _) = await rig()
        await model.handle(started(.zoom))
        capture.holding.withLock { $0 = true }
        let starting = Task { await model.startCapture(.zoom, mode: .transcribeOnly) }
        #expect(await eventually { model.captureState == .starting })
        await model.handle(started(.teams))
        await model.handle(ended(.zoom))
        capture.holding.withLock { $0 = false }
        await starting.value
        #expect(await eventually { model.ending?.app == .zoom })
    }

    @Test func aSecondStartArrivingBeforeTheFirstShowsIsIgnored() async {
        let (model, capture, _, _) = await rig()
        async let first: Void = model.startCapture(.zoom, mode: .transcribeOnly)
        async let second: Void = model.startCapture(.zoom, mode: .transcribeOnly)
        _ = await (first, second)
        #expect(capture.starts.count == 1)
    }

    @Test func anotherAppEndingStopsNothing() async {
        let (model, _, _, _) = await rig()
        await capturing(model)
        await model.handle(started(.teams))
        await model.handle(ended(.teams))
        #expect(model.ending == nil)
        #expect(model.captureState.isActive)
    }

    @Test func manualStopCancelsTheCountdown() async {
        let (model, _, _, _) = await rig()
        await capturing(model)
        await model.handle(ended())
        await model.stopCapture()
        #expect(model.ending == nil)
        #expect(model.captureState == .idle)
    }
}

private final class TestClock: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
    func now() -> Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

@Suite @MainActor struct MeetingConnectionLossTests {
    private struct Rig {
        let model: MeetingsModel
        let capture: FakeCapture
        let prompter: FakePrompter
        let sleep: ManualSleep
        let signals: ScriptedConnectionSignals
        let clock: TestClock
    }

    private func rig(minutes: Int? = nil) async -> Rig {
        let capture = FakeCapture()
        let prompter = FakePrompter()
        let sleep = ManualSleep()
        let signals = ScriptedConnectionSignals()
        let clock = TestClock()
        var services = AppServices.preview()
        let settings = InMemorySettingsStore()
        if let minutes { await settings.set(minutes, for: SettingsKey.meetingResumeMinutes) }
        services.settings = settings
        services.meetingCapture = capture
        services.meetingPrompts = prompter
        services.connectionSignals = signals
        let model = MeetingsModel(services: services, clock: { clock.now() }, sleep: { _ in try await sleep.sleep() })
        model.start()
        _ = await following(capture: capture, prompter: prompter)
        await model.handle(started())
        await model.startCapture(.zoom, mode: .transcribeOnly)
        _ = await eventually { if case .capturing = model.captureState { true } else { false } }
        _ = await eventually { signals.openStreams == 1 }
        // The watcher has read the setting once it takes the first signal.
        signals.send(.appAudio(active: true))
        _ = await eventually { model.resumeFacts.appAudioActive }
        return Rig(model: model, capture: capture, prompter: prompter, sleep: sleep, signals: signals, clock: clock)
    }

    @Test func networkDownWhenTheCallEndsWaitsInsteadOfCountingDown() async {
        let r = await rig()
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.model.connection?.reason == .networkDown })
        #expect(r.model.ending == nil)
        #expect(r.model.captureState.isActive)
        #expect(r.capture.connectionLog.withLock { $0 } == ["lost:networkDown"])
        #expect(await eventually { r.prompter.connectionNotices.withLock { $0 } == ["lost:10"] })
    }

    @Test func aRealEndStillCountsDown() async {
        let r = await rig()
        await r.model.handle(ended())
        #expect(r.model.connection == nil)
        #expect(r.model.ending?.app == .zoom)
        #expect(r.capture.connectionLog.withLock { $0 }.isEmpty)
    }

    @Test func theCallReturningResumesTheSameMeeting() async {
        let r = await rig()
        let prompts = r.prompter.presented.count
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.model.connection != nil })
        r.clock.advance(184)
        await r.model.handle(started())
        #expect(r.model.connection == nil)
        #expect(r.model.resumeNotice?.seconds == 184)
        #expect(r.capture.connectionLog.withLock { $0 } == ["lost:networkDown", "resumed"])
        #expect(r.capture.starts.count == 1)
        #expect(r.prompter.presented.count == prompts)
        #expect(r.model.captureState.isActive)
        #expect(r.model.ending == nil)
    }

    @Test func audioReturningWhileTheAppIsAliveResumes() async {
        let r = await rig()
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.model.connection != nil })
        // The call helper is still running: the app thinks it is in a call, so its sound is the call.
        r.signals.send(.appInCall(true))
        r.signals.send(.appAudio(active: true))
        #expect(await eventually { r.model.connection == nil })
        #expect(await eventually { r.capture.connectionLog.withLock { $0 } == ["lost:networkDown", "resumed"] })
    }

    @Test func theWaitRunningOutStartsTheUsualCountdown() async {
        let r = await rig()
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.sleep.count >= 1 })
        r.clock.advance(601)
        r.sleep.fire()
        #expect(await eventually { r.model.ending?.app == .zoom })
        #expect(r.model.waitExpired)
        #expect(r.model.connection == nil)
        // Waiting more cancels the countdown and waits again.
        await r.model.keepWaitingForCall()
        #expect(r.model.connection != nil)
        #expect(r.model.ending == nil)
        #expect(!r.model.waitExpired)
    }

    @Test func theWindowFollowsTheSetting() async {
        let r = await rig(minutes: 3)
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.model.connection != nil })
        #expect(r.model.connection?.window == 180)
    }

    @Test func stopAndSaveWhileWaitingStopsAtOnce() async {
        let r = await rig()
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.model.connection != nil })
        await r.model.stopCapture()
        #expect(r.model.captureState == .idle)
        #expect(r.model.connection == nil)
        #expect(r.model.finishedTranscriptID != nil)
    }

    @Test func aCrashWhileSoundFlowedWaitsAndResumesOnRelaunch() async {
        let r = await rig()
        r.signals.send(.appPresent(false))
        #expect(await eventually { r.model.connection?.reason == .appRestarting })
        await r.model.handle(ended())
        #expect(r.model.connection != nil)
        r.signals.send(.appPresent(true))
        r.signals.send(.appInCall(true))
        r.signals.send(.appAudio(active: true))
        #expect(await eventually { r.model.connection == nil })
        #expect(r.capture.connectionLog.withLock { $0 } == ["lost:appRestarting", "resumed"])
    }

    @Test func sleepWaitsAndTheEndAfterWakeStopsAfterTheCountdown() async {
        let r = await rig()
        r.signals.send(.willSleep)
        #expect(await eventually { r.model.connection?.reason == .sleep })
        r.clock.advance(3600)
        r.signals.send(.didWake)
        #expect(await eventually { r.model.connection?.asleep == false })
        await r.model.handle(ended())
        #expect(r.model.connection == nil)
        #expect(r.model.ending?.app == .zoom)
    }

    @Test func wakingShowsItsOwnBannerAndChangeWaitTimeResizesTheWait() async {
        let r = await rig()
        r.signals.send(.willSleep)
        #expect(await eventually { r.model.bannerState == .waiting(.sleep, asleep: true) })
        r.signals.send(.didWake)
        #expect(await eventually { r.model.bannerState == .woke })
        #expect(r.model.bannerState.announcement(app: "Zoom", minutes: 10)?.contains("woke") == true)
        await r.model.changeWaitTime(minutes: 30)
        #expect(r.model.resumeWindowMinutes == 30)
        #expect(r.model.connection?.window == 1800)
    }

    @Test func showTheGapAsksTheTranscriptToScrollToIt() async {
        let r = await rig()
        // A meeting that has no transcript yet has nothing to show.
        if let id = r.model.liveDraftID {
            #expect(r.model.requestGapReveal() == id)
            #expect(GapRevealCenter.shared.take(key: id))
            #expect(!GapRevealCenter.shared.take(key: id))
        } else {
            #expect(r.model.requestGapReveal() == nil)
        }
    }

    @Test func keepRecordingAfterAWaitEndedClosesTheGap() async {
        let r = await rig()
        r.signals.send(.willSleep)
        #expect(await eventually { r.model.connection?.reason == .sleep })
        r.signals.send(.didWake)
        #expect(await eventually { r.model.connection?.asleep == false })
        await r.model.handle(ended())
        #expect(r.model.ending?.app == .zoom)
        await r.model.keepRecordingAfterEnd()
        #expect(r.capture.connectionLog.withLock { $0 } == ["lost:sleep", "resumed"])
        #expect(r.model.resumeNotice != nil)
        #expect(r.model.ending == nil)
    }

    @Test func aLostConnectionAfterKeepRecordingNeverLeavesAnOpenGap() async {
        let r = await rig()
        await r.model.keepRecordingAfterEnd()
        r.signals.send(.willSleep)
        #expect(await eventually { r.model.connection?.reason == .sleep })
        r.signals.send(.didWake)
        #expect(await eventually { r.model.connection?.asleep == false })
        r.clock.advance(3600)
        await r.model.receive(.tick)
        #expect(r.model.connection == nil)
        #expect(r.model.ending == nil)
        #expect(r.capture.connectionLog.withLock { $0 } == ["lost:sleep", "resumed"])
    }

    @Test func theResumedNoticeGoesByItselfAndEachBannerStateHasWordsForVoiceOver() async {
        let r = await rig()
        #expect(r.model.bannerState == .hidden)
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.model.bannerState == .waiting(.networkDown, asleep: false) })
        let waiting = r.model.bannerState.announcement(app: "Zoom", minutes: 10)
        #expect(waiting?.contains("Connection lost") == true && waiting?.contains("10 minutes") == true)
        r.clock.advance(30)
        await r.model.handle(started())
        #expect(r.model.bannerState == .resumed)
        #expect(r.model.bannerState.announcement(app: "Zoom", minutes: 10)?.contains("Back in the call") == true)
        // It stays until its time is up, and then goes without anyone dismissing it.
        #expect(
            await eventually {
                r.sleep.fire()
                return r.model.resumeNotice == nil
            })
        #expect(r.model.bannerState == .hidden)
        #expect(ConnectionBannerState.hidden.announcement(app: "Zoom", minutes: 10) == nil)
    }

    @Test func aTickBeforeTheDeadlineWaitsAgain() async {
        let r = await rig()
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.sleep.count == 1 })
        // The sleeping clock ran ahead of the date clock: the deadline is still in the future.
        r.sleep.fire()
        #expect(await eventually { r.sleep.count == 1 })
        #expect(r.model.connection != nil)
    }

    @Test func quittingWhileWaitingLosesNothing() async {
        let r = await rig()
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.model.connection != nil })
        // Quitting stops the capture the usual way: the transcript is returned and the meeting is saved.
        await r.model.stopCapture()
        #expect(r.capture.stops.withLock { $0 } == 1)
        #expect(r.model.finishedTranscriptID == r.capture.transcriptID)
    }

    /// Written only when EARMARK_RENDER_DIR is set, for review against the mock-ups.
    private func render<V: View>(_ view: V, name: String, dark: Bool) throws {
        guard let directory = ProcessInfo.processInfo.environment["EARMARK_RENDER_DIR"] else { return }
        let size = CGSize(width: 760, height: 230)  // the narrowest content width: the banner wraps
        let host = NSHostingView(rootView: view.padding(16).frame(width: size.width, height: size.height).background(DSColor.paper))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: directory).appending(path: "\(name)-\(dark ? "dark" : "light").png"))
    }

    @Test func theBannerRendersEachState() async throws {
        for dark in [false, true] {
            let r = await rig()
            r.signals.send(.network(up: false))
            _ = await eventually { !r.model.resumeFacts.networkUp }
            await r.model.handle(ended())
            _ = await eventually { r.model.connection != nil }
            try render(ConnectionBanner(model: r.model), name: "connection-waiting", dark: dark)
            #expect(r.model.connection != nil)
            r.clock.advance(601)
            r.sleep.fire()
            _ = await eventually { r.model.waitExpired }
            try render(ConnectionBanner(model: r.model), name: "connection-expired", dark: dark)
            #expect(r.model.waitExpired)
            r.clock.advance(5)
            await r.model.handle(started())
            _ = await eventually { r.model.resumeNotice != nil }
            try render(ConnectionBanner(model: r.model), name: "connection-resumed", dark: dark)
            #expect(r.model.resumeNotice != nil)
        }
    }

    @Test func keepWaitingFromTheNotificationRestartsTheWindow() async {
        let r = await rig()
        r.signals.send(.network(up: false))
        _ = await eventually { !r.model.resumeFacts.networkUp }
        await r.model.handle(ended())
        #expect(await eventually { r.model.connection != nil })
        r.clock.advance(400)
        await r.model.handle(MeetingPromptResponse(app: .zoom, action: .keepWaiting))
        #expect(r.model.connection?.remaining(at: r.clock.now()) == 600)
    }
}

@Suite @MainActor struct MeetingPolicySelectionTests {
    @Test func selectionShowsAtOnceAndKeepsTheRestOfThePolicy() async {
        let store = InMemorySettingsStore()
        await store.set(MeetingPolicy(app: .zoom, recordVideo: true), for: SettingsKey.meetingPolicy(MeetingApp.zoom.rawValue))
        let (model, _, _, _) = make(store: store)
        await model.loadPolicies()
        model.select(.autoTranscribe, for: .zoom)
        #expect(model.policy(for: .zoom).behavior == .autoTranscribe)
        #expect(
            await eventually {
                let saved = await store.value(for: SettingsKey.meetingPolicy(MeetingApp.zoom.rawValue), as: MeetingPolicy.self)
                return saved?.behavior == .autoTranscribe && saved?.recordVideo == true
            })
    }
}

@Suite @MainActor struct MeetingCaptureNoticeTests {
    @Test func problemsDisappearWhenTheyClearAndWhenCaptureEnds() async {
        let (model, capture, prompter, _) = make()
        model.start()
        _ = await following(capture: capture, prompter: prompter)
        _ = await eventually { (capture?.noticeSubscriptions.value ?? 0) > 0 }
        await model.startCapture(.zoom, mode: .transcribeOnly)
        capture?.report(["No sound from the meeting yet."])
        #expect(await eventually { model.captureNotices.count == 1 })
        capture?.report([])
        #expect(await eventually { model.captureNotices.isEmpty })
        capture?.report(["Video is not being recorded. Audio continues."])
        #expect(await eventually { model.captureNotices.count == 1 })
        await model.stopCapture()
        #expect(model.captureNotices.isEmpty)
    }
}

@Suite @MainActor struct MeetingOwnedCaptionsTests {
    @Test func liveStopStopsTheWholeMeetingOnlyWhenTheCaptionsAreItsOwn() async {
        let capture = FakeCapture()
        var services = AppServices.preview()
        services.meetingCapture = capture
        let live = LiveModel(services: services)
        capture.setOwnsLive(false)
        await live.stop()
        #expect(capture.stopCount == 0)
        capture.setOwnsLive(true)
        await live.stop()
        #expect(capture.stopCount == 1)
    }
}

/// A live session that is running and has a transcript, whoever owns it.
private final class UsersOwnCaptions: LiveSessionControlling {
    let id = TranscriptID()
    func start(_ config: LiveSessionConfig) async throws {}
    func stop() async -> TranscriptID? { id }
    func state() -> AsyncStream<LiveSessionState> { AsyncStream { $0.finish() } }
    func lines() -> AsyncStream<[CaptionLine]> { AsyncStream { $0.finish() } }
    func activeTranscriptID() async -> TranscriptID? { id }
}

@Suite @MainActor struct MeetingForeignCaptionsTests {
    /// The user's own captions are running: their transcript and lines are never presented as the meeting's.
    @Test func foreignCaptionsAreNotOpenedFromTheMeetingCard() async throws {
        let capture = FakeCapture()
        var services = AppServices.preview()
        services.settings = InMemorySettingsStore()
        services.meetingCapture = capture
        services.live = UsersOwnCaptions()
        let model = MeetingsModel(services: services)
        model.start()
        _ = await following(capture: capture, prompter: nil)
        await model.startCapture(.zoom, mode: .transcribeOnly)
        #expect(await eventually { model.currentMeeting != nil && !model.showsLiveTranscript })
        #expect(await model.liveTranscriptID() == nil)
        capture.setOwnsLive(true)
        #expect(await model.liveTranscriptID() != nil)
    }
}

@MainActor
@Suite("Meeting capture choices and rows")
struct MeetingCaptureChoiceTests {
    @Test("a browser chosen for one capture is not reused for the next")
    func targetIsNotKept() async {
        let (model, capture, _, _) = make()
        let candidate = LiveMeetingCandidate(
            id: "meet", app: .meet, label: "Google Meet in Safari", detail: "", targetBundleID: "com.apple.Safari")
        await model.consent.load()
        await model.startCapture(candidate, mode: .transcribeAndRecord)
        #expect(model.pendingRecording?.targetBundleID == "com.apple.Safari")
        model.cancelConsent()
        await model.startCapture(.zoom, mode: .transcribeOnly)
        #expect(capture?.targets == [nil])
    }

    @Test("the meeting being captured is not listed as a finished one")
    func inProgressRow() {
        var row = MeetingRowInfo(meeting: Meeting(app: .zoom, startedAt: Date()), title: "Zoom", speakerCount: nil)
        row.isInProgress = true
        #expect(row.capturesDescription == "In progress")
    }
}

