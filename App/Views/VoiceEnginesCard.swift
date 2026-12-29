import EngineKit
import StudioKit
import SwiftUI

/// Every engine that can speak a voice, on its Edit page, with the two that need something made
/// first: SuperTonic (learns the recording) and Dia (needs one).
struct VoiceEnginesCard: View {
    @Environment(AppModel.self) private var model
    let slug: String
    let player: PreviewPlayer

    @State private var diaError: String?

    var body: some View {
        let _ = model.voicesVersion   // re-read the pack when something is made or the recording changes
        let caps = model.voiceCapabilities(slug)
        let others = BackendID.on(.studio).filter { $0.packEngineID != BackendID.supertonic.rawValue }
        let working = others.filter { caps.supports($0) }
        let locked = others.filter {
            !caps.supports($0) && caps.hasSource && $0.needsRefText && $0.controls.voiceClone != .none
        }
        VStack(alignment: .leading, spacing: 12) {
            Text("ENGINES").font(.system(size: 9, weight: .semibold, design: .monospaced))
                .tracking(2.0).foregroundStyle(Brand.fgFaint)
            if !working.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .topLeading)],
                          alignment: .leading, spacing: 8) {
                    ForEach(working, id: \.self) { engine in
                        row(engine.displayName, on: true,
                            detail: model.downloads.state(for: engine) == .ready ? nil : "not downloaded")
                    }
                }
            }
            if !locked.isEmpty {
                Text("Add a transcript to use: " + locked.map(\.displayName).joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if caps.hasSource || caps.supports(.supertonic) {
                Divider()
                row("SuperTonic", on: caps.supports(.supertonic),
                    detail: caps.supports(.supertonic) ? nil : "not made yet")
                SupertonicVoiceCard(slug: slug, player: player, titled: false).padding(.leading, 20)
            }
            Divider()
            dia(ready: caps.supports(.dia2))
        }
        .accessibilityIdentifier("voice-engines")
    }

    private func row(_ name: String, on: Bool, detail: String?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.caption).foregroundStyle(on ? Brand.accent : Brand.fgFaint)
            Text(name).font(.callout).lineLimit(1)
            if let detail { Text(detail).font(.caption).foregroundStyle(Brand.fgFaint).lineLimit(1) }
        }
    }

    @ViewBuilder private func dia(ready: Bool) -> some View {
        row("Dia, for two-voice Dialogue", on: ready, detail: ready ? nil : "needs a recording")
        if !ready {
            HStack(spacing: 10) {
                Button(model.diaUpgradeSlug == slug ? "Making Dia-compatible…" : "Make Dia-compatible") {
                    diaError = nil
                    Task {
                        // The license sheet resumes this by itself.
                        if let failure = await model.makeDiaCompatible(slug: slug), model.licensePromptBackend == nil {
                            diaError = failure
                        }
                    }
                }
                .disabled(model.diaUpgradeSlug != nil)
                if model.diaUpgradeSlug == slug { ProgressView().controlSize(.small) }
                Text("Records a short clip with this voice's own engine. Takes a minute.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.leading, 20)
            if let diaError {
                Text(diaError).font(.caption).foregroundStyle(.orange).padding(.leading, 20)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
