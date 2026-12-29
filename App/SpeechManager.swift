import EngineKit
import Foundation
import Observation
import SpeechKit

/// App-level speech facade: which engine the user picked, transcriber
/// construction, and Whisper model state. Owned by AppModel.
@MainActor @Observable
final class SpeechManager {
    enum EngineChoice: String, CaseIterable {
        case apple, whisper
        var label: String {
            switch self {
            case .apple: "Apple (built-in, on-device)"
            case .whisper: "Whisper (downloadable, on-device)"
            }
        }
    }

    let whisperModels: WhisperModelManager

    var engineChoice: EngineChoice {
        didSet { UserDefaults.standard.set(engineChoice.rawValue,
                                           forKey: "speechEngine") }
    }
    var whisperVariant: String {
        didSet { UserDefaults.standard.set(whisperVariant,
                                           forKey: "speechWhisperVariant") }
    }
    var languageHint: String {
        didSet { UserDefaults.standard.set(languageHint,
                                           forKey: "speechLanguageHint") }
    }

    init(modelRoot: URL, uiTest: Bool) {
        let defaults = UserDefaults.standard
        whisperModels = WhisperModelManager(
            root: modelRoot.appendingPathComponent("whisper"),
            uiTest: uiTest)
        engineChoice = EngineChoice(
            rawValue: defaults.string(forKey: "speechEngine") ?? "") ?? .apple
        whisperVariant = defaults.string(forKey: "speechWhisperVariant")
            ?? WhisperModelCatalog.defaultVariant
        languageHint = defaults.string(forKey: "speechLanguageHint") ?? ""
    }

    var effectiveLanguageHint: String? {
        languageHint.isEmpty ? nil : languageHint
    }

    /// True when the chosen whisper model can actually run right now.
    var whisperReady: Bool {
        whisperModels.state(for: whisperVariant) == .ready
    }

    /// The Whisper model folder for Dia2 word timings, or nil when it isn't
    /// downloaded yet.
    ///
    /// Separate from `makeTranscriber()` on purpose. That one answers "what did
    /// the user pick for DICTATION", and its answer defaults to Apple, whose
    /// recognizer has no word timings — Dia2 alignment built from it always
    /// threw. Dia2 does not get a choice: Whisper or nothing.
    var wordTimingModelFolder: URL? {
        whisperReady ? whisperModels.directory(for: whisperVariant) : nil
    }

    /// Build a transcriber for the current choice. Falls back to Apple when
    /// Whisper is selected but its model isn't downloaded.
    func makeTranscriber() -> any Transcriber {
        if UITestMode.isActive { return FakeTranscriber() }
        switch engineChoice {
        case .whisper where whisperReady:
            return WhisperTranscriber(
                modelFolder: whisperModels.directory(for: whisperVariant))
        case .whisper, .apple:
            return AppleTranscriber(
                locale: effectiveLanguageHint.map(Locale.init(identifier:))
                    ?? .current)
        }
    }

    /// Ask for speech-recognition permission when the Apple engine will run.
    func ensureAuthorized() async -> Bool {
        if UITestMode.isActive { return true }
        if engineChoice == .whisper && whisperReady { return true }
        return await AppleTranscriber.requestAuthorization()
    }
}
