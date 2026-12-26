import AppKit

#if DEBUG
// Hosted unit tests need an application run loop, without opening the listener's library.
if let path = ProcessInfo.processInfo.environment["XCTestBundlePath"],
   URL(fileURLWithPath: path).lastPathComponent == "GloamVoiceStudioTests.xctest" {
    NSApplication.shared.run()
    exit(0)
}
#endif

if HeadlessMode.isActive {
    HeadlessVoiceStudioApp.main()
} else {
    GloamVoiceStudioApp.main()
}
