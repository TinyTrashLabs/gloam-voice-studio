import EngineKit
import NewsKit
import StudioKit

struct NewsBackendConflict: Error, Equatable, Sendable {
    let voices: [VoiceEngineConflict]

    var message: String {
        guard !voices.isEmpty else {
            return "Choose at least one voice before making an episode."
        }
        let names = voices.map(\.voiceID).joined(separator: ", ")
        return "These voices do not share an installed, licensed speech backend: \(names). Change a voice or install its model."
    }
}

/// Adapts the app's voice packs and model readiness into NewsKit's portable
/// compatibility rule. `installedBackends` must already be in the app's normal
/// preference order; the current backend is passed separately so it can win
/// without changing that order.
@MainActor
struct NewsBackendResolver {
    private let capabilities: (String) -> VoiceCapabilities
    private let usableBackends: [BackendID]
    private let currentBackend: BackendID?

    init(
        voices: VoiceLibrary,
        installedBackends: [BackendID],
        currentBackend: BackendID?,
        isLicenseAcknowledged: (BackendID) -> Bool
    ) {
        self.init(
            capabilities: voices.capabilities,
            installedBackends: installedBackends,
            currentBackend: currentBackend,
            isLicenseAcknowledged: isLicenseAcknowledged)
    }

    init(
        capabilities: @escaping (String) -> VoiceCapabilities,
        installedBackends: [BackendID],
        currentBackend: BackendID?,
        isLicenseAcknowledged: (BackendID) -> Bool
    ) {
        self.capabilities = capabilities
        self.usableBackends = installedBackends.filter {
            !$0.spec.needsLicenseAck || isLicenseAcknowledged($0)
        }
        self.currentBackend = currentBackend
    }

    func resolve(voiceSlugs: [String]) -> Result<BackendID, NewsBackendConflict> {
        let installedIDs = usableBackends.map(\.rawValue)
        let installedSet = Set(usableBackends)
        let support = Dictionary(uniqueKeysWithValues: Set(voiceSlugs).map { slug in
            let caps = capabilities(slug)
            let supported = Set(BackendID.allCases.filter {
                installedSet.contains($0) && caps.supports($0)
            }.map(\.rawValue))
            return (slug, supported)
        })
        switch EngineCompatibility.resolve(
            voices: voiceSlugs,
            support: support,
            installed: installedIDs,
            preference: currentBackend?.rawValue)
        {
        case .resolved(let raw):
            guard let backend = BackendID(rawValue: raw) else {
                return .failure(NewsBackendConflict(voices: []))
            }
            return .success(backend)
        case .conflict(let voices):
            return .failure(NewsBackendConflict(voices: voices))
        }
    }
}
