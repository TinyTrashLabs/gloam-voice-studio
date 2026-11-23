/// Installed speech backends that could individually speak a conflicting voice.
public struct VoiceEngineConflict: Equatable, Sendable {
    public let voiceID: String
    public let availableBackends: [String]

    public init(voiceID: String, availableBackends: [String]) {
        self.voiceID = voiceID
        self.availableBackends = availableBackends
    }
}

public enum EngineResolution: Equatable, Sendable {
    case resolved(String)
    case conflict([VoiceEngineConflict])
}

public enum EngineCompatibility {
    /// Supply installed, usable backend IDs in the host's normal preference order.
    /// The currently selected preference wins when all the voices support it.
    public static func resolve(
        voices: [String], support: [String: Set<String>], installed: [String], preference: String?
    ) -> EngineResolution {
        var seen = Set<String>()
        let choices = voices.filter { seen.insert($0).inserted }.map { voiceID in
            VoiceEngineConflict(voiceID: voiceID, availableBackends: installed.filter {
                support[voiceID]?.contains($0) == true
            })
        }
        guard !choices.isEmpty else { return .conflict([]) }
        let unavailable = choices.filter { $0.availableBackends.isEmpty }
        let usable = choices.filter { !$0.availableBackends.isEmpty }
        let common = usable.reduce(Set(installed)) { $0.intersection($1.availableBackends) }
        if !unavailable.isEmpty && (usable.isEmpty || !common.isEmpty) { return .conflict(unavailable) }
        if let preference, common.contains(preference) { return .resolved(preference) }
        if let first = installed.first(where: common.contains) { return .resolved(first) }

        // A voice that can use every candidate does not contribute to the conflict.
        let candidates = Set(choices.flatMap(\.availableBackends))
        return .conflict(choices.filter { Set($0.availableBackends) != candidates })
    }
}
