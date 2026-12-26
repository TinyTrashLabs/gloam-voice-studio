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
    func testFirstUnavailableVoiceIsAlreadyAnInclusionMinimalConflict() {
        let resolution = EngineCompatibility.resolve(
            voices: ["left", "missing", "either", "right", "also missing"],
            support: ["left": ["x"], "right": ["y"], "either": ["x", "y"]],
            installed: ["x", "y"], preference: "x")
        XCTAssertEqual(resolution, .conflict([.init(voiceID: "missing", availableBackends: [])]))
    }

    func testFlexibleVoicesAreOmittedAndTheEarliestConflictingAssignmentsWin() {
        let support: [String: Set<String>] = [
            "left": ["x"], "right": ["y"], "either": ["x", "y"], "extra": ["x", "y", "z"],
            "also left": ["x"]
        ]
        for (voices, expected) in [
            (["either", "left", "right", "extra", "also left"], ["left", "right"]),
            (["right", "also left", "extra", "left", "either"], ["right", "also left"])
        ] {
            let resolution = EngineCompatibility.resolve(voices: voices, support: support,
                                                         installed: ["x", "y", "z"], preference: nil)
            guard case let .conflict(details) = resolution else { return XCTFail("Expected a conflict") }
            XCTAssertEqual(details.map(\.voiceID), expected)
        }
    }

    func testThreePairwiseCompatibleVoicesCanAllBeNecessary() {
        let support: [String: Set<String>] = ["a": ["x", "y"], "b": ["y", "z"], "c": ["x", "z"]]
        let result = EngineCompatibility.resolve(voices: ["b", "c", "a"], support: support,
                                                 installed: ["z", "x", "y"], preference: "x")
        XCTAssertEqual(result, .conflict([.init(voiceID: "b", availableBackends: ["z", "y"]),
                                          .init(voiceID: "c", availableBackends: ["z", "x"]),
                                          .init(voiceID: "a", availableBackends: ["x", "y"])]))
    }
}
