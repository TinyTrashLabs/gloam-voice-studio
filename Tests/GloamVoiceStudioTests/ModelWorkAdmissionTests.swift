import EngineKit
import XCTest
@testable import GloamVoiceStudio

private actor AdmissionObservation {
    private(set) var works: [WorkSnapshot?] = []
    func record(_ work: WorkSnapshot?) { works.append(work) }
}

private final class AdmissionLanguageModel: LanguageModel, @unchecked Sendable {
    func complete(_ request: ChatRequest) async throws -> ChatResult {
        ChatResult(text: "ok", toolCalls: [],
                   usage: ChatUsage(promptTokens: 1, completionTokens: 1), wallSeconds: 0)
    }
}

private final class AdmissionLanguageProvider: LanguageModelProviding, @unchecked Sendable {
    let gate: AppWorkGate
    let observation: AdmissionObservation
    init(gate: AppWorkGate, observation: AdmissionObservation) {
        self.gate = gate; self.observation = observation
    }
    func loadModel(backend: LLMBackendID) async throws -> any LanguageModel {
        await observation.record(gate.snapshot().current)
        return AdmissionLanguageModel()
    }
    func didEvictModel() {}
}

private final class AdmissionSpeechModel: SpeechModel, @unchecked Sendable {
    let sampleRate = 24_000
    func synthesize(_ request: ProviderRequest) async throws -> [Float] { [0] }
}

private final class AdmissionSpeechProvider: ModelProviding, @unchecked Sendable {
    let gate: AppWorkGate
    let observation: AdmissionObservation
    init(gate: AppWorkGate, observation: AdmissionObservation) {
        self.gate = gate; self.observation = observation
    }
    func loadModel(backend: BackendID) async throws -> any SpeechModel {
        await observation.record(gate.snapshot().current)
        return AdmissionSpeechModel()
    }
    func didEvictModel() {}
}

final class ModelWorkAdmissionTests: XCTestCase {
    func testChatModelPreloadRunsInsideTheSharedPermit() async throws {
        let gate = AppWorkGate()
        let observation = AdmissionObservation()
        let engine = GloamEngine(
            provider: AdmissionSpeechProvider(gate: gate, observation: observation),
            languageProvider: AdmissionLanguageProvider(gate: gate, observation: observation))

        try await AppModel.preloadChatModel(.qwen3_1_7b, engine: engine, gate: gate)

        let works = await observation.works.compactMap { $0 }
        XCTAssertEqual(works, [WorkSnapshot(owner: .chat, operation: "load chat model")])
    }

    func testNeuralWarmRunsInsideTheSharedPermit() async throws {
        let gate = AppWorkGate()
        let observation = AdmissionObservation()
        let engine = GloamEngine(
            provider: AdmissionSpeechProvider(gate: gate, observation: observation))
        let request = SynthesisRequest(
            text: "Ready.", refAudioPath: "/fixture/reference.wav", refText: "Reference.",
            emotion: .neutral, speed: 1)

        try await AppModel.warmNeuralSpeech(
            .qwen06BANE, request: request, engine: engine, gate: gate)

        let works = await observation.works.compactMap { $0 }
        XCTAssertEqual(works, [WorkSnapshot(owner: .studio, operation: "warm neural speech")])
    }
}
