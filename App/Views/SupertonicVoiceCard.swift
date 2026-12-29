import AVFoundation
import EngineKit
import StudioKit
import SwiftUI

/// Makes a SuperTonic voice from a saved voice's recording. Cloning engines read the clip on every
/// line; SuperTonic learns it once and then speaks far faster than real time.
struct SupertonicVoiceCard: View {
    @Environment(AppModel.self) private var model
    let slug: String
    let player: PreviewPlayer
    /// Off inside the Edit page's engine list, which names it already.
    var titled = true

    @State private var sampling = false
    @State private var sampleError: String?
    @State private var confirmingRemake = false
    @State private var problems: [RecordingCheck.Problem] = []

    private var making: AppModel.SupertonicMaking? {
        model.supertonicMaking.flatMap { $0.slug == slug ? $0 : nil }
    }

    var body: some View {
        let _ = model.voicesVersion   // re-read the pack once a voice is made
        if model.voiceCapabilities(slug).hasSource {
            VStack(alignment: .leading, spacing: 8) {
                if titled {
                    Text("SUPERTONIC").font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .tracking(2.0).foregroundStyle(Brand.fgFaint)
                }
                if let making { progress(making) } else { idle(made: model.supertonicStyleURL(slug) != nil) }
                if let message = sampleError ?? failure {
                    Text(message).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("supertonic-voice-error")
                }
            }
            .task(id: "\(slug) \(model.voicesVersion)") { problems = await Self.check(try? model.voices.supertonicRecording(slug).url) }
            .onAppear(perform: clearNotice)
            .onChange(of: model.supertonicNotice) { clearNotice() }
        }
    }

    private nonisolated static func check(_ url: URL?) async -> [RecordingCheck.Problem] {
        guard let url, let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, let channels = buffer.floatChannelData else { return [] }
        let samples = Array(UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
        return RecordingCheck(samples: samples, sampleRate: file.processingFormat.sampleRate)?.problems ?? []
    }

    private var warning: String? {
        let found = problems.map {
            switch $0 {
            case .muffled: "sounds muffled"
            case .noisy: "has background noise or echo"
            case .short: "is short"
            }
        }
        guard !found.isEmpty else { return nil }
        return "This recording " + found.formatted(.list(type: .and))
            + ", so the voice may not come out well. 20 to 40 seconds, close to the mic in a quiet room, works best."
    }

    /// Seeing the result here is enough; the toolbar needn't repeat it.
    private func clearNotice() {
        if model.supertonicNotice?.slug == slug { model.supertonicNotice = nil }
    }

    private var failure: String? {
        model.supertonicError.flatMap { $0.slug == slug ? $0.message : nil }
    }

    private func progress(_ making: AppModel.SupertonicMaking) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ProgressView(value: making.fraction).progressViewStyle(.linear).frame(maxWidth: 320)
                if let part = making.fraction {
                    Text("\(Int(part * 100))%").font(.system(.caption, design: .monospaced))
                }
                Spacer()
                Button("Cancel") { model.cancelSupertonicVoice() }.font(.caption)
            }
            Text([making.note, making.remaining].compactMap { $0 }.joined(separator: " "))
                .font(.caption)
            Text("You can leave this page: it keeps going, and the toolbar shows when it's done. "
                 + "New lines wait until then.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("supertonic-voice-progress")
    }

    @ViewBuilder private func idle(made: Bool) -> some View {
        Text(made
             ? "This voice speaks on SuperTonic. Remake it after changing the recording."
             : "Teach this voice to SuperTonic, which speaks far faster than real time. It learns from "
                + "the recording on this Mac, which takes a minute or two. 20 to 40 seconds of clean speech works best.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if let warning {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("supertonic-recording-warning")
        }
        HStack(spacing: 10) {
            Button(made ? "Remake" : "Make SuperTonic Voice") {
                if made { confirmingRemake = true } else { make() }
            }
            .confirmationDialog("Remake this SuperTonic voice?", isPresented: $confirmingRemake) {
                Button("Remake", role: .destructive) { make() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The new one replaces the SuperTonic voice stored here now, including one that came with the voice.")
            }
            .disabled(model.supertonicMaking != nil)
            .help(model.supertonicMaking == nil ? "" : "Another voice is being made. Try again when it's done.")
            .accessibilityIdentifier("make-supertonic-voice")
            if made {
                Button(player.playingID == sampleID ? "Stop" : "Hear It") { hear() }
                    .disabled(sampling)
                    .accessibilityIdentifier("hear-supertonic-voice")
                if sampling { ProgressView().controlSize(.small) }
            }
        }
    }

    private func make() {
        sampleError = nil
        model.makeSupertonicVoice(slug: slug)
    }

    private var sampleID: String { "supertonic-\(slug)" }

    private func hear() {
        if player.playingID == sampleID { player.stop(); return }
        sampling = true
        sampleError = nil
        Task {
            defer { sampling = false }
            do { player.toggle(id: sampleID, data: try await model.supertonicSample(slug: slug), focus: model.audioFocus) }
            catch { sampleError = model.describeAny(error) }
        }
    }
}
