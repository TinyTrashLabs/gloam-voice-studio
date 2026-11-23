import NewsKit
import XCTest

final class EngineCompatibilityTests: XCTestCase {
    private let support: [String: Set<String>] = [
        "anchor": ["ordinary", "current", "offline"], "guest": ["ordinary", "current", "offline", "guest-only"]
    ]

    func testCurrentEngineWinsOnlyWhenInstalledAndShared() {
        let installed = ["guest-only", "ordinary", "current"]
        for (preference, expected) in [("current", "current"), ("offline", "ordinary"), ("guest-only", "ordinary")] {
            XCTAssertEqual(EngineCompatibility.resolve(voices: ["anchor", "guest"], support: support,
                                                       installed: installed, preference: preference), .resolved(expected))
        }
        XCTAssertEqual(EngineCompatibility.resolve(voices: ["guest", "anchor"], support: support,
                                                   installed: ["current", "ordinary"], preference: nil), .resolved("current"))
    }

    func testConflictNamesRestrictedVoicesOnceInAssignmentOrder() {
        let support: [String: Set<String>] = ["a": ["x"], "b": ["y"], "both": ["x", "y"]]
        XCTAssertEqual(EngineCompatibility.resolve(voices: ["both", "b", "a", "b"], support: support,
                                                   installed: ["x", "y"], preference: nil),
                       .conflict([.init(voiceID: "b", availableBackends: ["y"]),
                                  .init(voiceID: "a", availableBackends: ["x"])]))
    }

    func testNoUsableModelIdentifiesOnlyVoicesWithoutAnInstalledChoice() {
        XCTAssertEqual(EngineCompatibility.resolve(voices: ["anchor", "missing"], support: support,
                                                   installed: ["ordinary"], preference: nil),
                       .conflict([.init(voiceID: "missing", availableBackends: [])]))
        XCTAssertEqual(EngineCompatibility.resolve(voices: [], support: support, installed: ["ordinary"],
                                                   preference: nil), .conflict([]))
    }
    func testUnavailableVoiceDoesNotHideASeparateConflictAmongInstalledVoices() {
        let resolution = EngineCompatibility.resolve(
            voices: ["left", "missing", "either", "right"], support: ["left": ["x"], "right": ["y"], "either": ["x", "y"]],
            installed: ["x", "y"], preference: "x")
        XCTAssertEqual(resolution, .conflict([.init(voiceID: "left", availableBackends: ["x"]),
                                              .init(voiceID: "missing", availableBackends: []),
                                              .init(voiceID: "right", availableBackends: ["y"])]))
    }
}
