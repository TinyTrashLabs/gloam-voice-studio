import EngineKit
import SwiftUI
import UniformTypeIdentifiers
import StudioKit

enum StudioMode: String, CaseIterable {
    case single = "Single Line"
    case script = "Script"
}

struct StudioView: View {
    @Environment(AppModel.self) private var model
    @State private var takesVersion = 0
    @State private var player = PreviewPlayer()
    @State private var exportDoc: DataDocument?
    @State private var voicePickerOpen = false
    /// Independent from the sidebar's own expansion state — expanding a group in
    /// this popover must not affect (or be affected by) the sidebar.
    @State private var pickerExpandedBases: Set<String> = []
    @State private var showSaveDirection = false
    @State private var saveDirectionName = ""
    @State private var lineSelection = NSRange(location: 0, length: 0)
    @AppStorage("studioMode") private var modeRaw: String = StudioMode.single.rawValue
    @AppStorage("studioInspectorVisible") private var inspectorVisible = true
    @AppStorage("labModeEnabled") private var labModeEnabled = false
    @State private var transcribingSlug: String?
    @State private var transcribeError: String?
    @State private var worksWithOpen = false

    private var mode: StudioMode {
        StudioMode(rawValue: modeRaw) ?? .single
    }

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            mainColumn
                .frame(minWidth: 320, maxWidth: .infinity)
            // Fixed-width trailing pane, NOT an HSplitView/`.inspector` — both
            // keep or render their size past the window edge when the window
            // shrinks (the sidebar then slides off the left edge). A fixed
            // 300pt pane + flexible main column fits every window size.
            if inspectorVisible {
                Divider().overlay(Color.white.opacity(0.06))
                studioInspector
                    .frame(width: 300)
                    .background(Brand.ink2.opacity(0.5))
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    inspectorVisible.toggle()
                } label: {
                    Label("Model Controls", systemImage: "sidebar.trailing")
                        .foregroundStyle(inspectorVisible ? Brand.accent : Brand.fgDim)
                }
                .help("Toggle the model controls inspector")
                .accessibilityIdentifier("studio-inspector-toggle")
            }
        }
        .fileExporter(isPresented: .init(get: { exportDoc != nil },
                                         set: { if !$0 { exportDoc = nil } }),
                      document: exportDoc, contentType: .wav,
                      defaultFilename: "gloam-take") { _ in exportDoc = nil }
        .sheet(isPresented: $showSaveDirection) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Save Direction").font(.title3.bold())
                Text("Save the current Direction text as a reusable preset (saving over a "
                     + "matching name updates it).")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Name (e.g. Excited deep DJ)", text: $saveDirectionName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitSaveDirection() }
                HStack {
                    Spacer()
                    Button("Cancel") { showSaveDirection = false; saveDirectionName = "" }
                    Button("Save") { commitSaveDirection() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(saveDirectionName.trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(22).frame(width: 420)
        }
    }

    /// Auto-transcribe a voice's reference audio into `meta.refText` using the
    /// same STT engine the RECORD flow uses — unlocking the transcript-
    /// conditioned engines (qwen3-0.6b/1.7b, lux-tts) for this pack.
    private func transcribeRef(_ slug: String) {
        transcribingSlug = slug
        transcribeError = nil
        Task {
            defer { transcribingSlug = nil }
            do {
                let (_, refURL) = try model.voices.get(slug)
                let wav = try Data(contentsOf: refURL)
                let transcriber = model.speech.makeTranscriber()
                let hint = model.speech.effectiveLanguageHint
                let text = try await transcriber.transcribe(wavData: wav, languageHint: hint)
                    .text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    transcribeError = "Transcription came back empty — add it by hand in Edit."
                    return
                }
                try model.voices.update(slug, refText: text)
                model.voicesVersion += 1
            } catch {
                transcribeError = "Transcription failed: \(error.localizedDescription)"
            }
        }
    }

    /// The current engine, named in words, in the pack bar's one-line summary.
    private func packChip(_ label: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            if active {
                Image(systemName: "circle.fill").font(.system(size: 5)).foregroundStyle(.green)
            }
            Text(label).font(.caption2.weight(.medium)).lineLimit(1).fixedSize()
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(Color.white.opacity(active ? 0.09 : 0.04)))
        .overlay(Capsule().stroke(active ? Brand.accent.opacity(0.5) : Color.white.opacity(0.1),
                                  lineWidth: 1))
        .foregroundStyle(active ? Brand.fg : Brand.fgDim)
    }

    /// Switch the bench to `target` the way the toolbar picker does: select it,
    /// and load it when it's on disk (selection follows residency).
    private func switchEngine(to target: BackendID) {
        model.backend = target
        if model.downloads.state(for: target) == .ready {
            Task { await model.loadModel(target) }
        }
    }

    /// Manifest-driven pack summary for the selected voice: what can speak it,
    /// which engine is speaking it now, and — on a mismatch — one plain-words
    /// warning with a switch. Kept to one quiet line: the engine list used to
    /// be ten raw-id capsules that wrapped mid-word and dominated the bench;
    /// now it's a count that opens the list.
    @ViewBuilder
    private var voicePackBar: some View {
        if let slug = model.selectedVoiceSlug, let meta = try? model.voices.meta(slug) {
            // Read voicesVersion so a saved transcript re-derives capabilities
            // (and the engine list) without reselecting the voice.
            let _ = model.voicesVersion
            let caps = model.voiceCapabilities(slug)
            let renderable = caps.supports(model.backend)
            // What can SPEAK this voice, which is not what the pack contains.
            // `engines/` ids answer a different question: they include ids this
            // app cannot render at all (elevenlabs), and ids that mint a voice
            // from an instruct rather than speaking a stored one (qwen3-design).
            // `supports` is the predicate the sidebar and the mismatch warning
            // below already use — one answer everywhere.
            //
            // Derived from `BackendID.allCases`, never a curated list, and gated
            // on the `.studio` surface: dia2 can speak this voice (Dialogue uses
            // it) but is not a single-line Studio engine (issue #56).
            //
            // Partitioned rather than sorted by a `contains`-pair predicate:
            // that comparator is not a strict weak ordering, which can trap
            // inside Swift's sort.
            let compatible = BackendID.on(.studio).filter { caps.supports($0) }
            let orderedCompatible = compatible.filter { caps.carries($0) }
                + compatible.filter { !caps.carries($0) }
            // Every engine that can speak this voice, baked renditions first —
            // the targets for the switch menu.
            let affordable = compatible.filter { model.hasSufficientRAM(for: $0) }
            let targets = affordable.filter { caps.carries($0) }
                + affordable.filter { !caps.carries($0) }
            // Engines the pack would support if only the transcript existed —
            // shown disabled with the reason, so "why not qwen?" answers itself.
            let transcriptLocked = BackendID.allCases.filter {
                $0.surfaces.contains(.studio)
                    && !caps.supports($0) && caps.hasSource && $0.needsRefText
                    && $0.controls.voiceClone != .none
                    && model.hasSufficientRAM(for: $0)
            }
            let note = model.engineSwitchNote.flatMap { $0.to == model.backend ? $0 : nil }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    VoiceAvatarView(slug: slug, name: meta.name,
                                    avatarURL: model.voiceAvatarURL(slug), size: 20)
                    Text(meta.name).font(.callout.weight(.semibold))
                        .lineLimit(1).truncationMode(.tail)
                        .layoutPriority(1)
                    if renderable {
                        packChip(model.backend.displayName, active: true)
                            .help("Speaking with \(model.backend.displayName)")
                    }
                    if orderedCompatible.isEmpty {
                        Text("no engine can speak this voice yet")
                            .font(.caption2).foregroundStyle(Brand.fgFaint)
                            .lineLimit(1)
                    } else {
                        Button { worksWithOpen.toggle() } label: {
                            HStack(spacing: 3) {
                                Text(orderedCompatible.count == 1
                                     ? "Works with 1 engine"
                                     : "Works with \(orderedCompatible.count) engines")
                                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                            }
                            .font(.caption).foregroundStyle(Brand.fgDim)
                            .lineLimit(1).fixedSize()
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Every engine that can speak \(meta.name)")
                        .accessibilityIdentifier("pack-bar-works-with")
                        .popover(isPresented: $worksWithOpen, arrowEdge: .bottom) {
                            worksWithList(orderedCompatible, caps: caps,
                                          transcriptLocked: transcriptLocked)
                        }
                    }
                    if caps.hasSource && !caps.hasRefText {
                        // A missing transcript silently halves the cloning
                        // roster (qwen/lux condition on it) — say so, and fix
                        // it in one click via the same STT the RECORD flow uses.
                        if transcribingSlug == slug {
                            ProgressView().controlSize(.mini)
                            Text("transcribing…").font(.caption2).foregroundStyle(Brand.fgFaint)
                                .lineLimit(1).fixedSize()
                        } else {
                            Text("transcript missing").font(.caption2).foregroundStyle(Brand.fgFaint)
                                .lineLimit(1).fixedSize()
                            Button("Transcribe") { transcribeRef(slug) }
                                .font(.caption2).buttonStyle(.borderless)
                                .foregroundStyle(Brand.accent)
                                .fixedSize()
                                .help("Auto-transcribe the reference audio — unlocks the "
                                      + "transcript-conditioned engines (Qwen, LuxTTS)")
                                .accessibilityIdentifier("pack-bar-transcribe")
                        }
                    }
                    Spacer(minLength: 0)
                }
                if !renderable {
                    // The only place this is said: the Generate row stays quiet
                    // about it (one warning, not two).
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10)).foregroundStyle(.orange)
                        Text("\(model.backend.displayName) can't speak \(meta.name) — pick an engine that can")
                            .font(.caption).foregroundStyle(Brand.fgDim)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        if !targets.isEmpty || !transcriptLocked.isEmpty {
                            engineSwitchMenu("Switch engine", targets: targets, caps: caps,
                                             transcriptLocked: transcriptLocked)
                        }
                        Spacer(minLength: 0)
                    }
                    .accessibilityIdentifier("pack-bar-mismatch")
                } else if let note {
                    // The automatic switch, said once and quietly, with a way
                    // to choose differently.
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 9)).foregroundStyle(Brand.fgFaint)
                        Text("Switched to \(note.to.displayName) for \(note.voice)")
                            .font(.caption).foregroundStyle(Brand.fgFaint)
                            .lineLimit(1).truncationMode(.tail)
                            .help("\(note.from.displayName) can't speak \(note.voice), so Studio "
                                  + "moved to the engine you last used that can.")
                        if targets.count > 1 {
                            engineSwitchMenu("Change", targets: targets, caps: caps,
                                             transcriptLocked: [])
                        }
                        Spacer(minLength: 0)
                        Button { model.engineSwitchNote = nil } label: {
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                                .foregroundStyle(Brand.fgFaint)
                        }
                        .buttonStyle(.borderless)
                        .help("Dismiss")
                    }
                    .accessibilityIdentifier("pack-bar-switched")
                }
                if let error = transcribeError {
                    Text(error).font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(Color.white.opacity(renderable ? 0.02 : 0.035)))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .stroke(renderable ? Color.white.opacity(0.05) : Color.orange.opacity(0.25),
                        lineWidth: 1))
            .accessibilityIdentifier("voice-pack-bar")
        }
    }

    /// The engine menu shared by the mismatch warning and the switched note.
    private func engineSwitchMenu(_ title: String, targets: [BackendID], caps: VoiceCapabilities,
                                  transcriptLocked: [BackendID]) -> some View {
        Menu(title) {
            ForEach(targets, id: \.self) { target in
                Button {
                    switchEngine(to: target)
                } label: {
                    if target == model.backend {
                        Label(target.displayName, systemImage: "checkmark")
                    } else {
                        Text(caps.carries(target)
                             ? "\(target.displayName) — pre-rendered" : target.displayName)
                    }
                }
                .disabled(target == model.backend)
            }
            if !transcriptLocked.isEmpty {
                Divider()
                ForEach(transcriptLocked, id: \.self) { locked in
                    Button("\(locked.displayName) needs a transcript of the recording") {}
                        .disabled(true)
                }
            }
        }
        .menuStyle(.borderlessButton).fixedSize()
        .controlSize(.small)
        .font(.caption)
        .accessibilityIdentifier("pack-bar-switch")
    }

    /// The popover behind "Works with N engines": one row per engine in words,
    /// the current one marked, each one a click away.
    private func worksWithList(_ engines: [BackendID], caps: VoiceCapabilities,
                               transcriptLocked: [BackendID]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(engines, id: \.self) { engine in
                let current = engine == model.backend
                let ready = model.downloads.state(for: engine) == .ready
                let ramOK = model.hasSufficientRAM(for: engine)
                Button {
                    if !current { switchEngine(to: engine) }
                    worksWithOpen = false
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Brand.accent)
                            .opacity(current ? 1 : 0)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(engine.displayName)
                                .foregroundStyle(current ? Brand.fg : (ready ? Brand.fgDim : Brand.fgFaint))
                            Text(caps.carries(engine)
                                 ? "pre-rendered" + (ready ? "" : " · not downloaded")
                                 : "cloned from the recording" + (ready ? "" : " · not downloaded"))
                                .font(.caption2).foregroundStyle(Brand.fgFaint)
                        }
                        Spacer(minLength: 12)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(current ? Color.white.opacity(0.06) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // The current engine stays enabled so it doesn't render dimmed;
                // clicking it just closes the list.
                .disabled(!current && (!ready || !ramOK || model.modelOpInFlight || model.isGenerating))
                .help(ready ? "" : "Download \(engine.displayName) from the engine menu in the toolbar first")
            }
            if !transcriptLocked.isEmpty {
                Divider().padding(.vertical, 4)
                Text("With a transcript: "
                     + transcriptLocked.map(\.displayName).joined(separator: ", "))
                    .font(.caption2).foregroundStyle(Brand.fgFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            }
        }
        .padding(8)
        .frame(width: 260)
        .accessibilityIdentifier("works-with-list")
    }

    /// Center column: mode switch + write/act/takes.
    @ViewBuilder
    private var mainColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            voicePackBar
            Picker("Mode", selection: Binding(
                get: { StudioMode(rawValue: modeRaw) ?? .single },
                set: { modeRaw = $0.rawValue })) {
                ForEach(StudioMode.allCases, id: \.self) {
                    Text($0.rawValue).tag($0)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("studio-mode")
            .help("Switch between single-line and script generation modes")

            if mode == .script {
                ScriptView()
            } else {
                singleModeStack
            }
        }
        .padding(16)
    }

    /// The selected voice's display name, for the voice-Direction actions.
    private var selectedVoiceName: String? {
        model.selectedVoiceSlug.map { (try? model.voices.meta($0).name) ?? $0 }
    }

    private func commitSaveDirection() {
        model.saveDirection(named: saveDirectionName)
        saveDirectionName = ""
        showSaveDirection = false
    }

    /// One scrolling page of sections — VOICE, WRITE, tags, then TAKES — with
    /// the Generate bar pinned underneath it.
    ///
    /// It used to be a `VSplitView` of two independently scrolling panes. That
    /// gave the bench its own small viewport, and on an engine whose tag list
    /// runs to three rows the Generate button fell past the bottom of it; with
    /// scroll indicators hidden and the takes shelf directly below, the button
    /// read as simply missing. Sections in one scroll view cannot do that.
    ///
    /// The Generate bar stays outside the scroll view deliberately: the button
    /// you press to do the thing must never be the thing that scrolled away.
    @ViewBuilder
    private var singleModeStack: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    benchControls
                    tagSection
                    actBar

                    // TAKES is a section of the same page now, not a pane. An
                    // inner ScrollView here would fight this one, so the takes
                    // simply lay out at full height and the page scrolls them.
                    VStack(alignment: .leading, spacing: 0) {
                        zoneLabel("TAKES")
                        if model.variants.isEmpty && earlierTakes.isEmpty {
                            VStack(spacing: 10) {
                                Text("No takes yet — write a line and press Generate (⌘↩).")
                                    .font(.caption).foregroundStyle(Brand.fgFaint)
                                SiblingAppsFootnote(campaign: .takesEmptyState)
                            }
                            .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
                        } else {
                            VStack(spacing: 10) {
                                ForEach(model.variants) { variant in
                                    variantCard(variant)
                                }
                                ForEach(earlierTakes, id: \.id) { entry in
                                    earlierTakeRow(entry)
                                }
                            }
                            .padding(.top, 6)
                        }
                    }
                    .accessibilityIdentifier("takes-region")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Always shown, never the overlay kind that fades out. The bug
            // this screen just had was a control below the fold with nothing
            // on screen suggesting there WAS a fold.
            .scrollIndicators(.visible)
        }
    }

    /// Inspector content: everything about HOW the engine speaks (speaker,
    /// direction, language, delivery, speed, advanced sampling) — the DIRECT
    /// card that used to sit mid-column.
    @ViewBuilder
    private var studioInspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    zoneLabel("DIRECT")
                    Spacer()
                    Button("Reset to defaults") { model.resetGenerationSettings() }
                        .font(.caption)
                        .disabled(model.isGenerating)
                        .accessibilityIdentifier("reset-knobs")
                        .help("Restore delivery, speed, direction, language, and sampling defaults")
                }
                directCard
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
    }

    @ViewBuilder
    private var emotionPicker: some View {
        @Bindable var model = model
        FlowLayout(spacing: 6) {
            ForEach(AppModel.emotionOrder, id: \.self) { emotion in
                let selected = model.emotion == emotion
                Button {
                    model.emotion = emotion
                } label: {
                    Text(emotion.rawValue.capitalized)
                        .font(.system(.caption, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(selected
                                ? Brand.accent.opacity(0.18)
                                : Color.white.opacity(0.04)))
                        .overlay(
                            Capsule().stroke(selected
                                ? Brand.accent
                                : Color.white.opacity(0.12), lineWidth: 1))
                        .foregroundStyle(selected ? Brand.accent : Brand.fgDim)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("emotion-chip-\(emotion.rawValue)")
                .help(takeSummary(for: emotion))
            }
        }
    }

    /// What picking `emotion` renders from for the selected voice — the take the line's language ×
    /// this style chooses (`VoiceTakeGrid.choose`), so the text says exactly what the render does.
    private func takeSummary(for emotion: Emotion) -> String {
        let style = emotion.rawValue
        guard let slug = model.selectedVoiceSlug, let grid = model.voices.takeGrid(of: slug),
              let name = try? model.voices.meta(slug).name else {
            return "Uses the voice's \(style) take for the line's language when it has one — add takes "
                + "in the voice's editor."
        }
        return grid.styleSummary(voiceName: name, style: style)
            + " The line's language is the Language setting, or the text's own on Auto."
    }

    /// The delivery control for the current backend's emotion mechanism: a
    /// continuous model-native knob for `.liveKnob` (what the model actually takes),
    /// the acted-variant emotion picker for `.variantClipOnly`, the live inline
    /// `[marker]` picker for `.inlineMarker` (Fish), the Emotion picker plus an
    /// Expression menu for `.directed` (Breeze — both become words in its
    /// instruction), nothing for `.textDriven`.
    @ViewBuilder
    private func deliveryControls(_ controls: ControlSurface) -> some View {
        @Bindable var model = model
        switch model.backend.emotionMechanism {
        case .liveKnob(.exaggeration):
            if let r = controls.knobs.exaggeration {
                knobRow("Exaggeration", $model.exaggerationOverride, r,
                        desc: "Emotional intensity — Chatterbox's exaggeration (~0.3–0.7 typical). "
                            + "Lower CFG weight in Advanced as you push this up.")
            }
        case .liveKnob(.temperature):
            if let r = controls.knobs.temperature {
                knobRow("Dynamics", $model.temperatureOverride, r,
                        desc: "Delivery energy — sampling temperature. Higher is livelier and less "
                            + "predictable. Fish's emotion itself comes from the inline [tags] above.")
            }
        case .variantClipOnly:
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text("Emotion").font(.caption).foregroundStyle(Brand.fgDim); Spacer() }
                emotionPicker
                Text(takeSummary(for: model.emotion))
                    .font(.caption2).foregroundStyle(Brand.fgFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("emotion-take-summary")
            }
        case .inlineMarker:
            // Emotion lives in the inline `[tags]` above (TagChipsView) — the full,
            // trained Fish vocabulary. No separate picker here (that duplicated it).
            Text("Emotion & sounds: use the [tags] above — click to insert, or type them "
                 + "inline. Dynamics (temperature) is in Advanced.")
                .font(.caption2).foregroundStyle(Brand.fgFaint)
                .fixedSize(horizontal: false, vertical: true)
        case .directed:
            VStack(alignment: .leading, spacing: 6) {
                HStack { Text("Emotion").font(.caption).foregroundStyle(Brand.fgDim); Spacer() }
                emotionPicker
                HStack(spacing: 6) {
                    Text("Expression").font(.caption).foregroundStyle(Brand.fgDim)
                    Picker("", selection: $model.expression) {
                        Text("None").tag(VoiceExpression?.none)
                        Divider()
                        ForEach(VoiceExpression.allCases, id: \.self) { expr in
                            Text(expr.label).tag(VoiceExpression?.some(expr))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 160)
                    .accessibilityIdentifier("expression-picker")
                    .help("An acted delivery — whisper, angry, laughing… — added to the Direction")
                }
                Text("Both become words in the model's direction, after anything you write "
                     + "in Direction — they work on a cloned voice too. An acted take of the "
                     + "voice is used instead when it has one: " + takeSummary(for: model.emotion))
                    .font(.caption2).foregroundStyle(Brand.fgFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("emotion-take-summary")
            }
        case .dialogueTags:
            // Delivery comes from the model's own inline (laughs)-style vocabulary.
            // The chips that insert them arrive with Script mode; nothing to render yet.
            EmptyView()
        case .textDriven, .none:
            EmptyView()
        }
    }

    /// Knobs minus the live emotion knob (surfaced as the primary delivery control),
    /// so the Advanced disclosure never shows a second control for the same parameter.
    private func advancedOnlyKnobs(_ k: Knobs, mechanism: EmotionMechanism) -> Knobs {
        var out = k
        if case .liveKnob(let knob) = mechanism {
            switch knob {
            case .temperature: out.temperature = nil
            case .exaggeration: out.exaggeration = nil
            }
        }
        return out
    }

    @ViewBuilder
    private var speedControls: some View {
        @Bindable var model = model
        HStack(spacing: 6) {
            Text("Speed")
            Slider(value: $model.speed, in: 0.5...2.0, step: 0.05)
                .frame(minWidth: 60, maxWidth: 160)
                .help("Adjust speech rate (0.5x–2.0x)")
            Text(String(format: "%.2f×", model.speed))
                .font(.system(.caption, design: .monospaced))
        }
    }

    static let languages: [(String, String)] = [
        ("auto", "Auto"), ("english", "English"), ("chinese", "Chinese"),
        ("japanese", "Japanese"), ("korean", "Korean"), ("german", "German"),
        ("french", "French"), ("russian", "Russian"), ("portuguese", "Portuguese"),
        ("spanish", "Spanish"), ("italian", "Italian"),
    ]

    private func hasAnyKnob(_ k: Knobs) -> Bool {
        k.temperature != nil || k.topP != nil || k.topK != nil
            || k.repetitionPenalty != nil || k.exaggeration != nil || k.cfgWeight != nil
            || k.numSteps != nil || k.guidanceScale != nil || k.tShift != nil
            || k.speed != nil || k.returnSmooth != nil || k.cfgScale != nil
            || k.referenceGuidance != nil || k.seed != nil
    }

    @ViewBuilder
    private func advancedKnobs(_ knobs: Knobs) -> some View {
        @Bindable var model = model
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                if let r = knobs.temperature {
                    knobRow("Temperature", $model.temperatureOverride, r,
                            desc: "Expressiveness. Low = flat & consistent; high = livelier but less predictable.")
                }
                if let r = knobs.topP {
                    // bench* route to the current backend's own sampler state
                    // (AppModel.samplerPaths) — Breeze's never mixes with Qwen's.
                    knobRow("Top-p", $model.benchTopP, r,
                            desc: "Variety of sound choices. Lower = steadier; 1.0 = the full range.")
                }
                if let r = knobs.topK {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Top-k")
                            Slider(value: Binding(
                                get: { Float(model.benchTopK) },
                                set: { model.benchTopK = Int($0) }),
                                in: Float(r.lowerBound)...Float(r.upperBound))
                                .frame(minWidth: 60, maxWidth: 160)
                            Text("\(model.benchTopK)").font(.system(.caption, design: .monospaced))
                        }
                        Text("How many options it considers each step. Lower = constrained; higher = varied.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if let r = knobs.repetitionPenalty {
                    knobRow("Repetition", $model.benchRepetitionPenalty, r,
                            desc: "Higher values reduce stutters and looping artifacts.")
                }
                if let r = knobs.exaggeration {
                    knobRow("Exaggeration", $model.exaggerationOverride, r,
                            desc: "Drives Chatterbox's emotional intensity.")
                }
                if let r = knobs.cfgWeight {
                    knobRow("CFG weight", $model.cfgWeight, r,
                            desc: "Chatterbox guidance strength. Lower it (~0.3) as Exaggeration rises "
                                + "so pacing doesn't rush.")
                }
                if let r = knobs.cfgScale {
                    knobRow("Guidance (CFG)", $model.breezeCfgScale, r,
                            desc: "How strongly the take follows your Direction, Emotion and "
                                + "Expression. Higher = more pronounced, less natural; 1 = off. "
                                + "No effect on a plain clone with nothing to follow.")
                }
                if let r = knobs.numSteps {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Steps")
                            Slider(value: Binding(
                                get: { Float(model.luxNumSteps) },
                                set: { model.luxNumSteps = Int($0) }),
                                in: Float(r.lowerBound)...Float(r.upperBound))
                                .frame(minWidth: 60, maxWidth: 160)
                            Text("\(model.luxNumSteps)").font(.system(.caption, design: .monospaced))
                        }
                        Text("Flow-matching sampling steps. 3–4 is the efficient sweet spot; higher "
                             + "trades latency for quality.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if let r = knobs.guidanceScale {
                    knobRow("Guidance", $model.luxGuidanceScale, r,
                            desc: "Classifier-free guidance scale — how strongly generation follows "
                                + "the reference identity.")
                }
                if let r = knobs.tShift {
                    knobRow("Schedule shift", $model.luxTShift, r,
                            desc: "Lower reduces pronunciation errors but softens quality, and vice versa.")
                }
                if let r = knobs.speed {
                    knobRow("Pace", $model.speed, r,
                            desc: "LuxTTS's native duration pacing (not a post-hoc resample — no pitch "
                                + "shift). Lower it if a fast reference rushes or drops words.")
                }
                if let r = knobs.referenceGuidance {
                    knobRow("Identity strength", $model.breezeReferenceGuidance, r,
                            desc: "Pulls a cloned take harder toward the reference voice — try it "
                                + "when the accent or timbre drifts. 1 = off. Slower: an extra pass "
                                + "per frame. No effect without a voice.")
                }
                if knobs.seed == true {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Toggle("Fixed seed", isOn: $model.breezeSeedLocked)
                            TextField("Seed", value: $model.breezeSeed, format: .number.grouping(.never))
                                .frame(width: 80)
                                .disabled(!model.breezeSeedLocked)
                                .accessibilityIdentifier("breeze-seed")
                            Button {
                                model.breezeSeed = Int.random(in: 1...999_999)
                            } label: { Image(systemName: "dice") }
                                .buttonStyle(.borderless)
                                .help("New seed")
                        }
                        Text("On = the same seed and settings give the same take, so you can hear "
                             + "what one slider changes. Off = a fresh take every time.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if knobs.returnSmooth != nil {
                    Toggle(isOn: $model.luxReturnSmooth) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sharp 48k output")
                            Text("On = the sharper dual-path 48k vocoder output; off = the smoother "
                                 + "24k-resampled path if you hear metallic artifacts.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        } label: {
            Label("Advanced — fine-tune the delivery", systemImage: "slider.horizontal.3")
        }
        .font(.callout)
    }

    @ViewBuilder
    private func knobRow(_ label: String, _ value: Binding<Float>,
                         _ range: ClosedRange<Float>, desc: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                Slider(value: value, in: range).frame(minWidth: 60, maxWidth: 160)
                Text(String(format: "%.2f", value.wrappedValue))
                    .font(.system(.caption, design: .monospaced))
            }
            Text(desc).font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// One-line "what this model does" explainer shown under the DIRECT label,
    /// so the available controls make sense for the selected model.
    private func directExplainer(_ b: BackendID) -> String {
        switch b {
        case .qwen06BANE:
            "Clones a voice from a reference clip and its transcript on the Neural Engine, so it runs beside a chat model on the GPU. Voices without a transcript can't use it."
        case .qwen17BANE:
            "The 1.7B clone model on the Neural Engine: a fuller, steadier clone than 0.6B, rendering at about real time, and it still runs beside a chat model on the GPU. Voices without a transcript can't use it."
        case .qwen06B, .qwen06BMobile, .qwen17B:
            "Clones a voice from a reference clip — pick one above. (To steer delivery with words, use qwen3-design or qwen3-custom instead.)"
        case .qwenDesign:
            "Invent a brand-new voice purely from your description — there's no voice to pick or clone."
        case .qwenCustom:
            "Describe how the voice should talk. Pick who is talking in the voice list — "
            + "the identity stays fixed; your Direction shapes the delivery."
        case .fishS2Pro:
            "Clone a voice (optional). Emotion & sounds come from the [tags] above; fine-tune dynamics in Advanced. Free-text Direction isn't supported here."
        case .breezeTTS2:
            "Pick a voice to clone it, write a Direction to design one from scratch, or do both "
            + "to steer a cloned voice's tone and pace. Emotion and Expression below add to that "
            + "Direction; sounds like (laugh) come from the chips above. English and Chinese."
        case .chatterbox:
            "Clone a voice and shape intensity with Emotion + Exaggeration. Free-text Direction isn't supported here."
        case .chatterboxTurbo:
            "Clone a voice; the emotional read comes from the reference clip. No manual delivery knobs."
        case .kokoro:
            "Kokoro speaks its own fixed voices — choose one in the voice list. It doesn't "
            + "clone or take free-text direction, and quality varies a lot by voice."
        case .luxTTS:
            "Clones a voice from a reference clip — the prosody comes entirely from that clip. "
            + "No free-text Direction; tune the flow-matching steps/guidance in Advanced instead."
        case .supertonic:
            "SuperTonic speaks its preset voices and any voice you've made for it: Edit a voice, then "
            + "Make SuperTonic Voice. Fast, multilingual, 44.1 kHz. No free-text Direction."
        case .supertonicANE:
            "SuperTonic on the Neural Engine, with its preset voices and any you've made for it. Far faster "
            + "than real time, and it leaves the GPU free. Steps trade speed for polish in Advanced. No Direction."
        case .pocketTTS:
            "Clones a voice from a reference clip (first ~10s) — the prosody comes from that "
            + "clip. No free-text Direction and no delivery knobs; each take samples fresh."
        case .dia2:
            "Two-speaker dialogue in one pass, English only. Delivery comes from inline "
            + "(laughs)-style tags; an optional reference clip conditions the voice."
        }
    }

    @ViewBuilder
    private var benchControls: some View {
        @Bindable var model = model

        // ── VOICE picker ────────────────────────────────────────────────────
        // Every backend that speaks a stored voice shows the picker — which now
        // includes the preset engines, whose voices used to be chosen from a
        // Speaker menu over in the Direct pane. Only qwen3-design is left out,
        // and it mints a voice from an instruct rather than speaking one.
        if !model.backend.controls.presetSpeakers.isEmpty
            || model.backend.controls.voiceClone != .none {
            zoneLabel("VOICE")
            let voices = model.voiceList
            // Custom popover dropdown (not a native Menu): AppKit menus flatten
            // custom SwiftUI views, so VoiceAvatarView collapsed to a bare monogram
            // and names dropped. A popover renders full SwiftUI, avatars included.
            Button {
                voicePickerOpen.toggle()
            } label: {
                HStack(spacing: 6) {
                    // `voiceList` holds base voices only; an acted take picked
                    // from the popover is looked up directly so the button
                    // names it instead of claiming no voice is selected.
                    if let slug = model.selectedVoiceSlug,
                       let voice = voices.first(where: { $0.slug == slug })
                           ?? (try? model.voices.meta(slug)) {
                        VoiceAvatarView(
                            slug: voice.slug,
                            name: voice.name,
                            avatarURL: model.voiceAvatarURL(voice.slug),
                            size: 22)
                        Text(voice.name)
                            .font(.system(.callout, design: .default))
                            .foregroundStyle(Brand.fg)
                    } else if model.selectedVoiceSlug == nil && model.backend.designsFromDirection {
                        Text("No voice · design from Direction")
                            .foregroundStyle(Brand.fgDim)
                    } else {
                        Text("Choose a voice")
                            .foregroundStyle(Brand.fgDim)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(Brand.fgFaint)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.12), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityIdentifier("voice-picker")
            .popover(isPresented: $voicePickerOpen, arrowEdge: .bottom) {
                voicePickerList(voices)
            }
        }

        // ── WRITE zone ──────────────────────────────────────────────────────
        zoneLabel("WRITE")
        HStack(alignment: .top, spacing: 8) {
            CaretTextEditor(text: $model.text, selection: $lineSelection,
                            axIdentifier: "line-editor")
                .frame(height: 110)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.035)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.09), lineWidth: 1))
            DictationButton(text: $model.text)
        }
    }

    /// TAGS, its own section between WRITE and the Generate bar.
    ///
    /// Still live after Dia2 left this screen, for two engines. Fish
    /// (`fish-s2-pro`) takes the curated free-form `[tag]` vocabulary
    /// TagChipsView carries by default — which is what the `.inlineMarker` copy
    /// under EMOTION points the user at. Breeze (`breeze-tts-2`) takes its own
    /// short `(laugh)`-style list (`BackendID.fixedNonverbalTags`), so it gets
    /// those chips and no free-form field. Dia2's own `(parenthesised)` sounds
    /// now live in the Dialogue composer.
    @ViewBuilder
    var tagSection: some View {
        // Free-form [marker] engines (Fish), or a documented fixed list (Breeze).
        if model.backend.spec.honorsTags || !model.backend.fixedNonverbalTags.isEmpty {
            @Bindable var model = model
            zoneLabel("TAGS")
            // An engine with a fixed vocabulary supplies it; one without gets
            // the curated free-form list. Dia2 is the first of the former, and
            // showing it the free-form list meant every chip inserted words it
            // would read out loud.
            let engineTags = model.nonverbalTags(for: model.backend)
            TagChipsView(text: $model.text, selection: $lineSelection,
                         engineTags: engineTags, allowsCustomTags: engineTags.isEmpty)
        }
    }

    /// The Generate row — its own section, between TAGS and TAKES.
    @ViewBuilder
    var actBar: some View {
        // ── ACT zone (no label per spec) ─────────────────────────────────────
        Divider().overlay(Color.white.opacity(0.06))
        // Why generation is blocked, or nil when it isn't. The engine/voice
        // mismatch used to be a note beside a working button, which is how a
        // take could come out in a voice nobody chose; it stops the button now.
        let blockedReason: String? = {
            guard let slug = model.selectedVoiceSlug else {
                // A backend that designs from a Direction (Breeze) needs no
                // voice — but it does need the Direction, or the take is an
                // unasked-for random speaker.
                guard model.backend.designsFromDirection else { return "Pick a voice in the sidebar." }
                return model.instruct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Pick a voice, or write a Direction to design one." : nil
            }
            let _ = model.voicesVersion
            guard !model.voiceCapabilities(slug).supports(model.backend) else { return nil }
            let name = (try? model.voices.meta(slug).name) ?? slug
            return "\(model.backend.displayName) can't speak “\(name)” — switch engine, "
                + "or pick a voice it can render."
        }()
        let voiceEngineMismatch = model.selectedVoiceSlug.map {
            !model.voiceCapabilities($0).supports(model.backend)
        } ?? false
        HStack(spacing: 10) {
            Button("Generate") { Task { await model.generate(takes: 1) } }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model.isGenerating || blockedReason != nil)
                .accessibilityIdentifier("generate")
                .help(blockedReason ?? "Synthesize this line (⌘↩)")
            Button("Generate A/B") { Task { await model.generate(takes: 2) } }
                .disabled(model.isGenerating || blockedReason != nil)
                .help(blockedReason ?? "Two takes to compare")
            if model.isGenerating { ProgressView().controlSize(.small) }
            // The engine/voice mismatch is already said once, in the pack bar
            // above, with its fix — the button's tooltip carries it here.
            if let blockedReason, !voiceEngineMismatch {
                Text(blockedReason)
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("generate-blocked")
            }
            Spacer()
        }

        if let error = model.generationError {
            Text(error).foregroundStyle(.red).font(.callout)
                .accessibilityIdentifier("generation-error")
        }
    }

    /// The DIRECT card — engine-facing controls, rendered in the inspector.
    @ViewBuilder
    private var directCard: some View {
        @Bindable var model = model
        let controls = model.backend.controls
        VStack(alignment: .leading, spacing: 10) {
            // Per-model explainer so the controls below make sense.
            Text(directExplainer(model.backend))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Direction (instruct)
            if controls.instruct != .none {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(controls.instruct == .required ? "Direction (required)" : "Direction")
                            .font(.caption).foregroundStyle(Brand.fgDim)
                        Spacer()
                        Menu {
                            Section("Examples") {
                                ForEach(AppModel.seededDirections) { preset in
                                    Button(preset.name) { model.instruct = preset.text }
                                }
                            }
                            if !model.savedDirections.isEmpty {
                                Section("Saved") {
                                    ForEach(model.savedDirections) { preset in
                                        Menu(preset.name) {
                                            Button("Use") { model.instruct = preset.text }
                                            Button("Delete", role: .destructive) {
                                                model.deleteSavedDirection(preset)
                                            }
                                        }
                                    }
                                }
                            }
                            Divider()
                            Button("Save current…") { showSaveDirection = true }
                                .disabled(model.instruct.trimmingCharacters(
                                    in: .whitespacesAndNewlines).isEmpty)
                            if model.canSaveVoiceDirection, let name = selectedVoiceName {
                                Button("Make this \(name)’s default") { model.saveDirectionAsVoiceDefault() }
                                    .disabled(model.instruct.trimmingCharacters(
                                        in: .whitespacesAndNewlines).isEmpty || model.directionIsVoiceDefault)
                                if model.selectedVoiceDirection != nil {
                                    Button("Remove \(name)’s default", role: .destructive) {
                                        model.clearVoiceDirection()
                                    }
                                }
                            }
                        } label: {
                            Label("Presets", systemImage: "text.badge.plus").font(.caption)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityIdentifier("direction-presets")
                        ExpandButton(text: $model.instruct, kind: .direction)
                    }
                    Text("Describe HOW it should sound — character, mood, pace, accent. Plain English, ~1–3 sentences.")
                        .font(.caption2).foregroundStyle(.secondary)
                    TextEditor(text: $model.instruct)
                        .font(.system(.callout, design: .default))
                        .frame(height: 54)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.035)))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.09), lineWidth: 1))
                        .accessibilityIdentifier("instruct-editor")
                    if model.directionIsVoiceDefault, let name = selectedVoiceName {
                        Label("\(name)’s default Direction", systemImage: "person.crop.circle.badge.checkmark")
                            .font(.caption2).foregroundStyle(Brand.fgDim)
                            .help("Filled in when you pick this voice. Edit it freely; “Make this "
                                  + "the default” in Presets saves a new one.")
                            .accessibilityIdentifier("voice-direction-badge")
                    }
                    if model.instruct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(#"e.g. "warm, slightly breathy, unhurried late-night radio host""#)
                            .font(.caption2).italic().foregroundStyle(Brand.fgFaint)
                    }
                    if controls.voiceClone != .none && model.selectedVoiceSlug != nil {
                        if model.backend.instructDirectsClone {
                            Text("Directing the selected voice — its identity stays; your Direction "
                                 + "shapes tone, pace and emotion. Choose “No voice” in the voice "
                                 + "picker to design one instead.")
                                .font(.caption2).foregroundStyle(Brand.fgFaint)
                        } else {
                            Text("A reference voice is selected — Direction is ignored (clone takes priority). "
                                 + "Clear the voice to design by description.")
                                .font(.caption2).foregroundStyle(.orange)
                        }
                    }
                }
            }
            // Language
            if controls.language {
                HStack {
                    Text("Language").font(.caption).foregroundStyle(Brand.fgDim)
                    Picker("", selection: $model.language) {
                        ForEach(Self.languages, id: \.0) { Text($0.1).tag($0.0) }
                    }.labelsHidden().frame(maxWidth: 160)
                        .help("Language of your text. Auto detects it.")
                }
            }
            // Delivery — the model-native continuous knob for liveKnob backends
            // (Exaggeration / Dynamics); the acted-variant picker for variantClipOnly;
            // nothing for textDriven (the Direction box is the control).
            deliveryControls(controls)
            speedControls
            // Advanced — remaining sampling knobs. The live knob is surfaced above,
            // so it's filtered out here to avoid two controls for one parameter.
            let advKnobs = advancedOnlyKnobs(controls.knobs, mechanism: model.backend.emotionMechanism)
            if hasAnyKnob(advKnobs) {
                advancedKnobs(advKnobs)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.02)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.05), lineWidth: 1))
        // Rebuild the whole pane on model change so the controls (and any retained
        // disclosure/field state) always match the selected model.
        .id(model.backend)
    }

    /// Popover list for the voice picker: avatar + name per row, with a
    /// checkmark on the current selection. Rendered in a popover so the custom
    /// avatar views actually draw (native menus flatten them).
    @ViewBuilder
    private func voicePickerList(_ voices: [VoiceMeta]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if model.backend.designsFromDirection {
                    // The only way to leave the voice out on purpose (the
                    // sidebar has no "none" row): Breeze then designs one
                    // from the Direction.
                    Button {
                        model.selectedVoiceSlug = nil
                        voicePickerOpen = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "wand.and.stars")
                                .frame(width: 22, height: 22)
                                .foregroundStyle(Brand.accent)
                            Text("No voice — design from Direction").foregroundStyle(Brand.fg)
                            Spacer()
                            if model.selectedVoiceSlug == nil {
                                Image(systemName: "checkmark").foregroundStyle(Brand.accent)
                            }
                        }
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 12)
                    .accessibilityIdentifier("voice-picker-none")
                    Divider()
                }
                if voices.isEmpty {
                    Text("No voices yet — add one in the sidebar.")
                        .font(.callout)
                        .foregroundStyle(Brand.fgDim)
                        .padding(10)
                }
                // The cached grouping, not a fresh one: this popover's list is
                // rebuilt on every redraw while it is open.
                ForEach(model.groupedVoiceList, id: \.base.slug) { group in
                    voicePickerRow(group.base, isVariant: false, variantCount: group.variants.count)
                    if pickerExpandedBases.contains(group.base.slug) {
                        ForEach(group.variants, id: \.slug) { variant in
                            voicePickerRow(variant, isVariant: true, variantCount: 0)
                        }
                    }
                }
            }
            .padding(6)
        }
        .frame(width: 240)
        .frame(maxHeight: 360)
        // Translucent over the popover's native glass chrome rather than
        // opaque ink — keeps the tint, lets the system material show.
        .background(Brand.ink2.opacity(0.5))
    }

    /// One VOICE-popover row. A base voice with acted variants shows a disclosure
    /// chevron and count badge; variants render indented, same visual language as
    /// the sidebar's `voiceRow` (VoiceSidebarView.swift) but without its hover-only
    /// play/edit/menu controls — this popover only selects.
    @ViewBuilder
    private func voicePickerRow(_ voice: VoiceMeta, isVariant: Bool, variantCount: Int) -> some View {
        let selected = model.selectedVoiceSlug == voice.slug
        // This popover picks the voice the CURRENT backend will speak with, so
        // (unlike the sidebar, where selection also means editing) rows the
        // backend can't render are disabled outright.
        let renderable = model.voiceCapabilities(voice.slug).supports(model.backend)
        HStack(spacing: 8) {
            if isVariant {
                Color.clear.frame(width: 16)
            } else if variantCount > 0 {
                Button {
                    if pickerExpandedBases.contains(voice.slug) {
                        pickerExpandedBases.remove(voice.slug)
                    } else {
                        pickerExpandedBases.insert(voice.slug)
                    }
                } label: {
                    Image(systemName: pickerExpandedBases.contains(voice.slug)
                          ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(Brand.fgDim)
                        .frame(width: 12)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(pickerExpandedBases.contains(voice.slug) ? "Collapse Variants" : "Expand Variants")
            } else {
                Color.clear.frame(width: 12)
            }
            Button {
                model.selectedVoiceSlug = voice.slug
                voicePickerOpen = false
            } label: {
                HStack(spacing: 8) {
                    VoiceAvatarView(
                        slug: voice.slug,
                        name: voice.name,
                        avatarURL: model.voiceAvatarURL(voice.slug),
                        size: isVariant ? 18 : 22)
                    Text(voice.name).foregroundStyle(renderable ? Brand.fg : Brand.fgFaint)
                    if !renderable {
                        Text("can't speak this voice")
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(Brand.fgFaint)
                    }
                    if variantCount > 0 {
                        Text("\(variantCount)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.white.opacity(0.08)))
                            .foregroundStyle(Brand.fgDim)
                    }
                    Spacer(minLength: 12)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Brand.accent)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? Color.white.opacity(0.07) : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!renderable)
            .help(renderable ? "" :
                  "\(voice.name) has no assets \(model.backend.rawValue) can render.")
        }
    }

    /// Tiny monospaced zone eyebrow label.
    @ViewBuilder
    private func zoneLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .tracking(2.0)
            .foregroundStyle(Brand.fgFaint)
    }

    @ViewBuilder
    private func variantCard(_ variant: Variant) -> some View {
        GroupBox {
            HStack(spacing: 12) {
                Text(variant.label)
                    .font(.system(.headline, design: .monospaced))
                    .padding(6)
                    .background(Circle().fill(Brand.gradient.opacity(0.25)))
                    .accessibilityIdentifier("variant-badge-\(variant.label)")
                SeekableWaveformView(wavData: variant.wavData,
                                     id: variant.id.uuidString, player: player)
                    .frame(height: 44)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(format: "%.2fs · wall %.2fs", variant.seconds,
                                variant.wallSeconds))
                    Text(String(format: "%.2fx realtime", variant.rtf))
                }
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Brand.fgDim)
                Button(player.playingID == variant.id.uuidString ? "Pause" : "Play") {
                    player.togglePlayback(id: variant.id.uuidString, data: variant.wavData, focus: model.audioFocus)
                }
                .accessibilityIdentifier("play-\(variant.label)")
                Button("Export…") {
                    // Re-encode with the provenance tag for files leaving the app.
                    let pcm = variant.wavData.dropFirst(44)
                    exportDoc = DataDocument(data: WAVEncoder.encode(
                        pcm16: Data(pcm), sampleRate: variant.sampleRate,
                        provenance: WAVEncoder.provenanceComment))
                }
                .help("Export this variant as a WAV file")
                deleteTakeButton(historyID: variant.historyID, playing: variant.id.uuidString)
                // Advanced: send this take to a Lab comparison. `wavData` is a
                // complete WAV (44-byte header + PCM), which is exactly what the
                // Lab ingests, so it goes across untouched.
                if labModeEnabled {
                    SendToLabMenu(label: studioClipLabel(variant), source: .studio) {
                        variant.wavData
                    }
                }
            }
            .padding(6)
        }
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Brand.accent.opacity(0.25), lineWidth: 1))
    }

    /// Every earlier take of the selected voice (its language and emotion takes included), newest
    /// first, from History. The batch just generated is already in the list above, so its entries
    /// are skipped.
    private var earlierTakes: [HistoryEntry] {
        _ = takesVersion   // re-read History after a delete
        guard let slug = model.selectedVoiceSlug else { return [] }
        let mine = model.history.list().filter { e in
            guard let v = e.voice else { return false }
            return v == slug || v.hasPrefix(slug + "-")
        }
        let shown = Set(model.variants.compactMap(\.historyID))
        return mine.filter { !shown.contains($0.id) }
    }

    /// Moves a take to the Trash, where it can be put back.
    private func deleteTake(historyID: String?, playing id: String) {
        if player.playingID == id { player.stop() }
        if let historyID { try? model.history.delete(historyID) }
        model.variants.removeAll { $0.id.uuidString == id }
        takesVersion += 1
    }

    private func deleteTakeButton(historyID: String?, playing id: String) -> some View {
        Button { deleteTake(historyID: historyID, playing: id) } label: { Image(systemName: "trash") }
            .buttonStyle(.borderless)
            .foregroundStyle(Brand.fgDim)
            .help("Move this take to the Trash")
            .accessibilityLabel("Delete take")
            .accessibilityIdentifier("delete-take")
    }

    @ViewBuilder
    private func earlierTakeRow(_ entry: HistoryEntry) -> some View {
        let id = "history-\(entry.id)"
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.text ?? "").lineLimit(2).font(.callout)
                Text([entry.backend, entry.voice].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(.caption2, design: .monospaced)).foregroundStyle(Brand.fgFaint)
            }
            Spacer(minLength: 8)
            Text(String(format: "%.1fs", entry.seconds))
                .font(.system(.caption, design: .monospaced)).foregroundStyle(Brand.fgDim)
            Button(player.playingID == id ? "Pause" : "Play") {
                if let url = try? model.history.wavURL(entry.id), let data = try? Data(contentsOf: url) {
                    player.togglePlayback(id: id, data: data, focus: model.audioFocus)
                }
            }
            deleteTakeButton(historyID: entry.id, playing: id)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Brand.accent.opacity(0.12), lineWidth: 1))
    }

    /// A legible Lab label for a Studio take: which variant (A/B), the voice, and
    /// a snippet of the line it spoke.
    private func studioClipLabel(_ variant: Variant) -> String {
        let voice = model.selectedVoiceSlug
            .flatMap { slug in model.voiceList.first { $0.slug == slug }?.name }
        let line = model.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let snippet = line.isEmpty ? "take" : String(line.prefix(40))
        let who = voice.map { "\($0) · " } ?? ""
        return "\(variant.label) · \(who)\(snippet)"
    }

}
