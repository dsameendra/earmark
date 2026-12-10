import AppKit
import DesignSystem
import FeatureEditor
import FeatureMenuBar
import FeatureSettings
import FeatureShell
import FeatureSupport
import SwiftUI

/// Keeps the app alive as a menu bar item after the main window closes (NAV-AC-16, MENU-AC-01).
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { UITestConfiguration.applyAppearance() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Work to finish before the app quits (stopping a running meeting capture). Set once by `AppEnvironment`.
    @MainActor static var terminationWork: (@MainActor () async -> Void)?

    /// Waits for `terminationWork`, but never longer than `terminationTimeout`: a stuck recorder must not block quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let work = Self.terminationWork
        guard work != nil || !PendingWrites.shared.isEmpty else { return .terminateNow }
        Self.terminationWork = nil
        let reply = TerminationReply(application: sender)
        Task { @MainActor in
            await PendingWrites.shared.flushAll()
            await work?()
            reply.send()
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.terminationTimeout)
            reply.send()
        }
        return .terminateLater
    }

    /// Answers `applicationShouldTerminate` exactly once, whichever of the work or the timeout finishes first.
    @MainActor private final class TerminationReply {
        private let application: NSApplication
        private var sent = false
        init(application: NSApplication) { self.application = application }
        func send() {
            guard !sent else { return }
            sent = true
            application.reply(toApplicationShouldTerminate: true)
        }
    }

    private static let terminationTimeout = Duration.seconds(15)
}

@main
struct EarmarkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var environment = AppEnvironment()

    /// Runs the pending migration off the main thread, then swaps the ready environment in.
    private func finishOpeningLibrary() async {
        guard environment.isOpeningLibrary else { return }
        environment = await AppEnvironment.openLibraryInBackground()
    }

    var body: some Scene {
        Window("Earmark", id: MainWindow.id) {
            if let message = environment.startupFailure {
                LibraryRecoveryView(message: message) { environment = AppEnvironment() }
            } else if environment.isOpeningLibrary {
                OpeningLibraryView().task { Task { await finishOpeningLibrary() } }  // unstructured: closing the window must not cancel the migration
            } else {
                ShellView(model: environment.shell)
                    .background(WorkspaceWindowChrome())
                    .environment(\.accessibilityPolicyOverride, UITestConfiguration.accessibilityPolicy)
                    .background(UITestWindowPlacement())
                    .onboardingLauncher(settings: environment.services.settings)
                    .background { if let packs = environment.translationPacks { TranslationPackHost(installer: packs) } }
                    .tint(DSColor.accent)
            }
        }
        .defaultSize(width: UITestConfiguration.width, height: UITestConfiguration.height)
        .defaultLaunchBehavior(.presented)
        .windowToolbarStyle(.unified)
        .restorationBehavior(AppEnvironment.usesMocks ? .disabled : .automatic)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .sidebar) {}  // the navigation pane is persistent: no Hide/Show Sidebar
            ShellCommands(model: environment.shell)
            PlayerZoomCommands()
            PlayerSizeCommands()
            OnboardingCommands(settings: environment.services.settings)
            UpdateCommands(updates: environment.updates)
            AboutCommands()
        }

        Window("", id: OnboardingWindow.id) {
            if let message = environment.startupFailure {
                LibraryRecoveryView(message: message) { environment = AppEnvironment() }
            } else if environment.isOpeningLibrary {
                OpeningLibraryView()
            } else {
                OnboardingWindowRoot(services: environment.services, router: environment.engineRouter)
                    .environment(\.accessibilityPolicyOverride, UITestConfiguration.accessibilityPolicy)
                    .background(WelcomeWindowPresentation())
                    .background(UITestWindowPlacement()).tint(DSColor.accent)
            }
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .windowManagerRole(.associated)
        .commandsRemoved()
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .defaultPosition(.center)
        .defaultSize(width: 940, height: 780)

        Window("About Earmark", id: "about") { AboutView() }
            .windowResizability(.contentSize)
            .defaultPosition(.center)

        Settings {
            if let message = environment.startupFailure {
                LibraryRecoveryView(message: message) { environment = AppEnvironment() }
            } else if environment.isOpeningLibrary {
                OpeningLibraryView()
            } else {
                SettingsRootView(dependencies: environment.settingsDependencies)
                    .background(WorkspaceWindowChrome(isSettings: true))
                    .environment(\.accessibilityPolicyOverride, UITestConfiguration.accessibilityPolicy)
                    .background(UITestWindowPlacement())
                    .onboardingLauncher(settings: environment.services.settings)
                    .tint(DSColor.accent)
            }
        }

        MenuBarExtra {
            if environment.startupFailure != nil || environment.isOpeningLibrary {
                LibraryUnavailableMenu(isOpening: environment.isOpeningLibrary)
            } else {
                MenuBarHost(environment: environment).tint(DSColor.accent)
                    .environment(\.accessibilityPolicyOverride, UITestConfiguration.accessibilityPolicy)
            }
        } label: {
            // The menu bar label always exists, so the window can be reopened after it was closed.
            MenuBarGlyphView(model: environment.menuBar).mainWindowOpener(environment.shell)
        }
        .menuBarExtraStyle(.window)
    }
}

enum MainWindow {
    static let id = "main"
}

/// Gives the shell a way to open or raise the main window from outside a view (global shortcuts, notifications).
private struct MainWindowOpener: ViewModifier {
    let shell: ShellModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            shell.showMainWindow = {
                openWindow(id: MainWindow.id)
                NSApplication.shared.activate()
            }
        }
    }
}

extension View {
    fileprivate func mainWindowOpener(_ shell: ShellModel) -> some View { modifier(MainWindowOpener(shell: shell)) }
}

/// Menu bar popover content wired to window opening and shell navigation.
private struct MenuBarHost: View {
    let environment: AppEnvironment
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        MenuBarContentView(
            model: environment.menuBar,
            actions: MenuBarActions(
                transcribeFile: {
                    showMainWindow()
                    environment.shell.presentImporter()
                },
                openQueue: {
                    showMainWindow()
                    environment.shell.select(.queue)
                },
                openLibrary: {
                    showMainWindow()
                    environment.shell.select(.library)
                },
                openMeetings: {
                    showMainWindow()
                    environment.shell.select(.meetings)
                },
                detectMeetings: {
                    showMainWindow()
                    environment.shell.select(.meetings)
                    Task { await environment.shell.meetings.detect() }
                },
                openLiveWorkspace: {
                    Task {
                        guard let id = await environment.services.live.activeTranscriptID() else { return }
                        showMainWindow()
                        environment.shell.openTranscript(id)
                    }
                },
                openMainWindow: showMainWindow,
                openSettings: {
                    NSApplication.shared.activate()
                    openSettings()
                },
                quit: { NSApplication.shared.terminate(nil) }),
            meetings: environment.shell.meetings)
    }

    private func showMainWindow() {
        openWindow(id: MainWindow.id)
        NSApplication.shared.activate()
    }
}

/// Menu bar label using the Earmark ear glyph. Idle is a template image (the system tints it for the
/// menu bar); recording composes the same glyph with the recording-red dot (never Ember) into an image
/// that redraws for the current appearance. Behaviour matches `MenuBarIconView`: pulse while recording
/// unless Reduce Motion is on (MENU-AC-07).
private struct MenuBarGlyphView: View {
    let model: MenuBarModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var dimmed = false

    var body: some View {
        let recording = model.status.isRecording
        let pulsing = recording && !reduceMotion
        Group {
            if recording {
                Image(nsImage: MenuBarGlyph.recording)
            } else {
                Image("MenuBarIdle")
            }
        }
        .opacity(pulsing && dimmed ? 0.55 : 1)
        .animation(DSMotion.pulse(AccessibilityPolicy(reduceMotion: !pulsing)) ?? DSMotion.exit.animation(), value: dimmed)
        .onChange(of: pulsing, initial: true) { _, isPulsing in dimmed = isPulsing }
        .accessibilityLabel("Earmark")
        .accessibilityValue(model.status.text)
    }
}

@MainActor
private enum MenuBarGlyph {
    /// Template ear tinted with the current label colour plus the non-template red dot asset.
    static let recording: NSImage = {
        let glyph = NSImage(named: "MenuBarIdle")
        let dot = NSImage(named: "MenuBarRecordingDot")
        let size = glyph?.size ?? NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            if let glyph {
                glyph.draw(in: rect)
                NSColor.labelColor.setFill()
                rect.fill(using: .sourceIn)
            }
            dot?.draw(in: rect)
            return true
        }
        image.isTemplate = false
        return image
    }()
}

/// A persistent-library failure is visible and blocks editing until the real library can be reopened.
private struct LibraryRecoveryView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.lg) {
            Text("Your library needs attention").font(DSTypography.title1)
            Text(message).foregroundStyle(DSColor.secondaryText).textSelection(.enabled)
            HStack {
                Button("Show library folder") {
                    if let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                        NSWorkspace.shared.open(root.appendingPathComponent("Earmark", isDirectory: true))
                    }
                }
                Button("Try Again", action: retry).buttonStyle(EmberButtonStyle())
            }
        }
        .padding(DSSpacing.xxl).frame(minWidth: 660, minHeight: 360)
        .background(DSColor.contentBackground)
        .accessibilityIdentifier("startup.libraryRecovery")
    }
}

/// Shown while a library update (backup, then migration) runs in the background.
private struct OpeningLibraryView: View {
    var body: some View {
        VStack(spacing: DSSpacing.md) {
            ProgressView().controlSize(.large)
            Text("Opening library\u{2026}").font(DSTypography.headline)
            Text("Earmark is updating your library. A backup is made first.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minWidth: 660, minHeight: 360)
        .background(DSColor.contentBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("startup.openingLibrary")
    }
}

private struct LibraryUnavailableMenu: View {
    var isOpening = false
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            Text(isOpening ? "Opening library\u{2026}" : "Library unavailable").font(DSTypography.headline)
            if !isOpening {
                Button("Open recovery") {
                    openWindow(id: MainWindow.id)
                    NSApplication.shared.activate()
                }
            }
            Button("Quit Earmark") { NSApplication.shared.terminate(nil) }
        }.padding(DSSpacing.lg)
    }
}
