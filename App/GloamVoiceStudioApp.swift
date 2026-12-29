import AppKit
import StudioKit
import SwiftUI

struct GloamVoiceStudioApp: App {
    @State private var model = AppModel()
    // Only reason for a delegate: `application(_:open:)` is how Launch Services
    // hands over a double-clicked / AirDropped .gvoice pack.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // Force the running Dock icon from the bundled four-bar artwork. This
        // makes local builds update immediately even when LaunchServices still
        // has an older icon cached for the stable bundle identifier.
        if let icon = Brand.appIcon {
            NSApplication.shared.applicationIconImage = icon
        }
        // In UI-test mode, reset persisted UI state so tests start from a clean
        // known state regardless of what previous runs left behind.
        let defaults = NewsLaunchOptions.defaults
        if UITestMode.isActive {
            defaults.removeObject(forKey: "studioMode")
            defaults.removeObject(forKey: "studioSection")
        }
        if let section = NewsLaunchOptions.current.section {
            defaults.set(section.rawValue, forKey: "studioSection")
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .task {
                    appDelegate.shutdown = { await model.shutdownForExit() }
                }
                .frame(minWidth: 960, minHeight: 620)
                .preferredColorScheme(.dark)
                // Explicit so controls match the icon whatever the user's
                // system accent is set to; the AccentColor asset covers the
                // rest of AppKit.
                .tint(Brand.accent)
                // Empty the window title — the GLOAM.FM lockup in the sidebar is
                // the brand, so the OS title text is redundant. (navigationTitle
                // empties the text but keeps the titlebar layout, so the toolbar
                // stays on the right; .windowStyle(.hiddenTitleBar) would shove
                // the toolbar to the leading edge.)
                .navigationTitle("")
        }
        .defaultAppStorage(NewsLaunchOptions.defaults)
        .defaultSize(width: 1280, height: 860)
        .commands {
            // Version + build right under "About", so you can confirm which
            // binary is running without guessing (a stale /Applications release
            // vs. a fresh dev build look identical apart from this line).
            CommandGroup(after: .appInfo) {
                Button("Version \(Brand.versionString)") {}
                    .disabled(true)
            }
            CommandGroup(after: .newItem) {
                Divider()
                TranscribeMenuButton()
                #if DEBUG
                Button("Migrate from gloam-voice-engine…") {
                    NotificationCenter.default.post(name: .gloamMigrate, object: nil)
                }
                #endif
            }
            // View → section switching, mirroring the toolbar scope control.
            CommandGroup(before: .toolbar) {
                SectionMenuButtons().defaultAppStorage(NewsLaunchOptions.defaults)
                Divider()
            }
            CommandGroup(replacing: .help) {
                DocsMenuButton()
                Link("Documentation on GitHub",
                     destination: URL(string:
                        "https://github.com/TinyTrashLabs/gloam-voice-studio/tree/main/docs")!)
                if let iPhone = SiblingApps.all.first(where: { $0.id == "studio-iphone" }) {
                    Link("Get the iPhone App",
                         destination: SiblingApps.link(iPhone, campaign: .helpMenu))
                }
            }
        }
        Window("Transcribe Audio", id: "transcribe") {
            TranscribeWindow()
                .environment(model)
                .preferredColorScheme(.dark)
        }
        Window("Documentation", id: "docs") {
            DocsWindow()
                .preferredColorScheme(.dark)
                .tint(Brand.accent)
        }
        .defaultSize(width: 900, height: 640)
        Settings {
            SettingsView()
                .environment(model)
                .preferredColorScheme(.dark)
                .tint(Brand.accent)
        }
    }
}

/// View-menu items for the main sections (⌘1/⌘2/⌘3/⌘4). Writes the same
/// AppStorage key the toolbar picker reads, so the two stay in lockstep.
private struct SectionMenuButtons: View {
    @AppStorage("studioSection") private var sectionRaw = StudioSection.studio.rawValue
    @AppStorage("labModeEnabled") private var labModeEnabled = false
    var body: some View {
        Button("Studio") { sectionRaw = StudioSection.studio.rawValue }
            .keyboardShortcut("1", modifiers: .command)
        Button("Create Voice") { sectionRaw = StudioSection.createVoice.rawValue }
            .keyboardShortcut("2", modifiers: .command)
        Button("Chat") { sectionRaw = StudioSection.chat.rawValue }
            .keyboardShortcut("3", modifiers: .command)
        Button("Dialogue") { sectionRaw = StudioSection.dialogue.rawValue }
            .keyboardShortcut("4", modifiers: .command)
        Button("News") { sectionRaw = StudioSection.news.rawValue }
            .keyboardShortcut("5", modifiers: .command)
        // ⌘6 only exists when Lab mode is on.
        if labModeEnabled {
            Button("Lab") { sectionRaw = StudioSection.lab.rawValue }
                .keyboardShortcut("6", modifiers: .command)
        }
    }
}

private struct TranscribeMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Transcribe Audio…") { openWindow(id: "transcribe") }
            .keyboardShortcut("t", modifiers: [.command, .shift])
    }
}

private struct DocsMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Gloam Documentation") { openWindow(id: "docs") }
            .keyboardShortcut("?", modifiers: .command)
    }
}
