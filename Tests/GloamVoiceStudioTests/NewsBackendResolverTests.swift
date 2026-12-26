import EngineKit
import Foundation
import NewsKit
import StudioKit
import XCTest
@testable import GloamVoiceStudio

@MainActor
final class NewsBackendResolverTests: XCTestCase {
    private func capabilities(_ engines: BackendID...) -> VoiceCapabilities {
        VoiceCapabilities(hasSource: true, hasRefText: true, engines: Set(engines.map(\.rawValue)))
    }

    private func resolver(
        support: [String: VoiceCapabilities],
        installed: [BackendID],
        current: BackendID? = nil,
        acknowledged: Set<BackendID> = []
    ) -> NewsBackendResolver {
        NewsBackendResolver(
            capabilities: { support[$0] ?? VoiceCapabilities(hasSource: false, hasRefText: false, engines: []) },
            installedBackends: installed,
            currentBackend: current,
            isLicenseAcknowledged: { acknowledged.contains($0) })
    }

    func testCurrentInstalledBackendWinsInsideCommonIntersection() throws {
        let resolver = resolver(
            support: ["host": capabilities(.qwen06B, .kokoro),
                      "guest": capabilities(.qwen06B, .kokoro)],
            installed: [.qwen06B, .kokoro], current: .kokoro)
        XCTAssertEqual(try resolver.resolve(voiceSlugs: ["host", "guest"]).get(), .kokoro)
    }

    func testNormalInstalledOrderWinsWhenCurrentIsNotShared() throws {
        let resolver = resolver(
            support: ["host": capabilities(.qwen06B, .luxTTS),
                      "guest": capabilities(.qwen06B, .luxTTS, .kokoro)],
            installed: [.luxTTS, .qwen06B, .kokoro], current: .kokoro)
        XCTAssertEqual(try resolver.resolve(voiceSlugs: ["host", "guest"]).get(), .luxTTS)
    }

    func testUninstalledAndUnacknowledgedBackendsAreExcludedFromConflicts() {
        let resolver = resolver(
            support: ["host": capabilities(.fishS2Pro), "guest": capabilities(.kokoro)],
            installed: [.fishS2Pro, .kokoro], current: .fishS2Pro)
        guard case let .failure(conflict) = resolver.resolve(voiceSlugs: ["host", "guest"]) else {
            return XCTFail("expected a conflict")
        }
        XCTAssertEqual(conflict.voices, [.init(voiceID: "host", availableBackends: [])])
        XCTAssertTrue(conflict.message.contains("host"))
    }

    func testSelectedBackendPersistsAndMissingSavedModelNeverReresolves() throws {
        let resolver = resolver(
            support: ["host": capabilities(.qwen06B, .kokoro)],
            installed: [.qwen06B, .kokoro], current: .qwen06B)
        let selected = try resolver.resolve(voiceSlugs: ["host"]).get()
        let job = NewsJob(
            id: UUID(), request: .story(storyID: "story", length: .oneMinute, voiceID: "host"),
            backendID: selected.rawValue)
        XCTAssertEqual(job.backendID, BackendID.qwen06B.rawValue)

        let failed = try job.reducing(.recover(availableBackends: [BackendID.kokoro.rawValue]))
        guard case let .failed(message) = failed.state else { return XCTFail("expected failure") }
        XCTAssertEqual(failed.backendID, BackendID.qwen06B.rawValue)
        XCTAssertTrue(message.contains(BackendID.qwen06B.rawValue))
    }
}
