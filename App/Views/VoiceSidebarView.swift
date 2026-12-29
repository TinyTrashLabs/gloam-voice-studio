import EngineKit
import StudioKit
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let gloamMigrate = Notification.Name("gloamMigrate")
}

struct VoiceSidebarView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("studioSection") private var sectionRaw = StudioSection.studio.rawValue
    @State private var expandedBases: Set<String> = []
    @State private var importerPresented = false
    @State private var exportDoc: DataDocument?
    @State private var exportName = ""
    @State private var actionError: String?
    @State private var migratePresented = false
    @State private var refPlayer = PreviewPlayer()
    @State private var catalogPresented = false
    @State private var pendingDeleteSlug: String?
    @State private var searchText = ""
    @State private var hoveredSlug: String?

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            // Brand lockup lives top-left in the sidebar — its proper home,
            // rather than floating in the bench where it read as misplaced.
            BrandLockup()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 12)
            Divider().overlay(Color.white.opacity(0.06))

            // Section switching moved to the window toolbar (ContentView's
            // mainToolbar) — the standard scope-control spot, with ⌘1/⌘2/⌘3.
            HStack(alignment: .center) {
                Text("VOICES")
                    .font(.system(size: 13, weight: .heavy))
                    .tracking(1.0)
                    .foregroundStyle(Brand.fgDim)
                Spacer()
                Button {
                    // One create surface: land on Create Voice in recording
                    // mode instead of a popup (the page hosts both paths).
                    model.editingVoiceSlug = nil
                    model.createVoiceSource = .record
                    sectionRaw = StudioSection.createVoice.rawValue
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("new-voice")
                .accessibilityLabel("New Voice")
                .help("Create a new voice from a recording or audio file")
                Button { importerPresented = true } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Import Voice Pack")
                .help("Import .gvoice voice packs")
                Button { catalogPresented = true } label: {
                    Image(systemName: "person.crop.circle.badge.plus")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Browse Voice Catalog")
                .help("Browse free downloadable voices")
                .accessibilityIdentifier("browse-catalog")
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 6)

            List(selection: $model.selectedVoiceSlug) {
                let shelves = filteredShelves
                if shelves.own.isEmpty && searchText.isEmpty {
                    // First-run empty state: say what a voice IS and offer all
                    // three ways in, instead of a one-liner pointing at "+".
                    VStack(alignment: .leading, spacing: 10) {
                        Text("No voices of your own yet")
                            .font(.callout.weight(.semibold))
                        Text("A voice is a reusable identity — record a clip, import a .gvoice pack, grab a free one, or make a bundled voice yours.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        VoiceEmptyStateActions()
                    }
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("voices-empty-state")
                }
                if shelves.own.isEmpty && shelves.bundled.isEmpty && !searchText.isEmpty {
                    Text("No voices match “\(searchText)”")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                }
                groupRows(shelves.own)
                // The engines' own voices, kept apart so they read as a shelf
                // to pick from rather than something the user made. Editing one
                // — a rename, an avatar, notes — promotes it: it becomes the
                // user's and moves up, and the shelf refills on next launch.
                if !shelves.bundled.isEmpty {
                    Section {
                        groupRows(shelves.bundled)
                    } header: {
                        Text("Bundled")
                    } footer: {
                        Text("Built into the engines. Edit one — rename it, add an avatar or notes — and it becomes yours.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("bundled-voices")
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $searchText, placement: .sidebar, prompt: "Search voices")
            .scrollContentBackground(.hidden)
            .fileImporter(isPresented: $importerPresented,
                          allowedContentTypes: [.gvoice, .zip],
                          allowsMultipleSelection: true) { result in
                importPacks(result)
            }
            .accessibilityIdentifier("voice-list")
            .sheet(isPresented: $catalogPresented) {
                VoiceCatalogView()
                    .environment(model)
            }
            .fileExporter(isPresented: .init(get: { exportDoc != nil },
                                             set: { if !$0 { exportDoc = nil } }),
                          document: exportDoc, contentType: .gvoice,
                          defaultFilename: exportName) { _ in exportDoc = nil }
            .alert("Voice Library", isPresented: .init(get: { actionError != nil },
                                                       set: { if !$0 { actionError = nil } })) {
                Button("OK") { actionError = nil }
            } message: { Text(actionError ?? "") }
            .confirmationDialog(
                "Delete “\(pendingDeleteSlug.flatMap { try? model.voices.meta($0).name } ?? "")”?",
                isPresented: .init(get: { pendingDeleteSlug != nil },
                                   set: { if !$0 { pendingDeleteSlug = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let slug = pendingDeleteSlug { delete(slug) }
                    pendingDeleteSlug = nil
                }
                .accessibilityIdentifier("confirm-delete-voice")
            } message: {
                Text("This permanently deletes the voice and cannot be undone.")
            }
            .onReceive(NotificationCenter.default.publisher(for: .gloamMigrate)) { _ in
                migratePresented = true
            }
            // Packs opened through Launch Services (double-click, Open With, an
            // accepted AirDrop) can land before this view exists — attaching
            // drains anything queued during launch as well as arming later opens.
            .onAppear { PackOpenHandler.shared.attach(model) }
            .onChange(of: PackOpenHandler.shared.openError) { _, error in
                guard let error else { return }
                actionError = error
                PackOpenHandler.shared.openError = nil
            }
            .background(
                Color.clear
                    .frame(width: 0, height: 0)
                    .fileImporter(isPresented: $migratePresented,
                                  allowedContentTypes: [.folder],
                                  allowsMultipleSelection: false) { result in
                        if case .success(let urls) = result, let url = urls.first {
                            migrateFromFolder(url)
                        }
                    }
            )
        }
    }

    /// One sidebar row. A base voice with acted variants shows a disclosure chevron
    /// and a count badge; variants render indented under their base, labeled by emotion.
    @ViewBuilder
    private func voiceRow(_ voice: VoiceMeta, isVariant: Bool, variantCount: Int) -> some View {
        let isPlaying = refPlayer.playingID == voice.slug
        // Engine-matched enablement: derived from the voice's pack contents
        // (source audio and/or engines/<id>/ renditions). Unrenderable rows
        // stay selectable (editing, persona) but dim and say what they DO work
        // on, so a supertonic-only pack isn't mistaken for broken.
        let caps = model.voiceCapabilities(voice.slug)
        let renderable = caps.supports(model.backend)
        // Row actions appear on hover and on the selected row, and never take
        // width from the name while hidden: a hovered row shows them as a
        // floating pill over the row's trailing end (an overlay, so the row's
        // layout doesn't jump on hover); the selected row reserves room for
        // them so its name truncates once, cleanly, instead of collapsing to
        // a single letter beside three always-on buttons. A playing sample
        // keeps its control visible so it can be stopped.
        let selected = model.selectedVoiceSlug == voice.slug
        let hovered = hoveredSlug == voice.slug
        let showActions = hovered || selected || isPlaying
        let actionsWidth: CGFloat = isVariant ? 48 : 72
        let label = VoiceRowLabel(voice)
        HStack(spacing: 8) {
            if isVariant {
                Color.clear.frame(width: 16)
            } else if variantCount > 0 {
                Button { toggleExpanded(voice.slug) } label: {
                    Image(systemName: expandedBases.contains(voice.slug) ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(Brand.fgDim)
                        .frame(width: 12)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(expandedBases.contains(voice.slug) ? "Collapse Variants" : "Expand Variants")
            } else {
                Color.clear.frame(width: 12)
            }
            VoiceAvatarView(slug: voice.slug, name: voice.name,
                            avatarURL: model.voiceAvatarURL(voice.slug),
                            size: isVariant ? 20 : 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(isVariant ? variantEmotionLabel(voice.slug) : label.title)
                        .font(isVariant ? .callout : .body)
                        .foregroundStyle(renderable ? Brand.fg : Brand.fgDim)
                        .lineLimit(1).truncationMode(.tail)
                        // The name outranks every badge beside it.
                        .layoutPriority(1)
                    if !renderable && !isVariant {
                        // Minimal indicator — the full engine list lives in the
                        // tooltip, keeping the row quiet (dim name + one glyph).
                        let supported = BackendID.on(.studio).filter { caps.supports($0) }.map(\.displayName)
                        Image(systemName: "speaker.slash")
                            .font(.system(size: 9))
                            .foregroundStyle(Brand.fgFaint)
                            .help(supported.isEmpty
                                  ? "\(label.title)'s pack has no renderable assets."
                                  : "\(model.backend.displayName) can't speak \(label.title) — it works on: \(supported.joined(separator: ", ")).")
                    }
                    if variantCount > 0 {
                        Text("\(variantCount)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.white.opacity(0.08)))
                            .foregroundStyle(Brand.fgDim)
                            .fixedSize()
                            .help("\(variantCount) takes")
                    }
                }
                if !isVariant, let subtitle = label.subtitle {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, selected ? actionsWidth : 0)
        }
        .overlay(alignment: .trailing) {
            if showActions {
                rowActions(voice, isVariant: isVariant, isPlaying: isPlaying, tint: Brand.fg)
                    .padding(.horizontal, selected ? 0 : 4).padding(.vertical, 2)
                    .background {
                        if !selected {
                            Capsule().fill(Brand.ink2)
                                .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))
                        }
                    }
            }
        }
        .contentShape(Rectangle())
        .tag(voice.slug)
        .onHover { inside in
            if inside { hoveredSlug = voice.slug }
            else if hoveredSlug == voice.slug { hoveredSlug = nil }
        }
        .contextMenu { voiceActions(voice) }
    }

    /// Play / Edit / ⋯ for one row. Only shown on hover, selection, or while
    /// the row's sample plays — see `voiceRow`.
    @ViewBuilder
    private func rowActions(_ voice: VoiceMeta, isVariant: Bool, isPlaying: Bool,
                            tint: Color) -> some View {
        HStack(spacing: 4) {
            Button { previewRef(voice) } label: {
                ZStack {
                    if isPlaying { EqualizerBars(color: Brand.accent) }
                    else {
                        Image(systemName: "play.fill").font(.system(size: 10))
                            .foregroundStyle(tint)
                    }
                }
                .frame(width: 22, height: 22)
                .contentShape(Circle())
            }
            .buttonStyle(.borderless)
            .help(isPlaying ? "Stop preview" : "Play sample")
            .accessibilityIdentifier("play-voice")
            .accessibilityLabel("Preview Voice")

            if !isVariant {
                Button { openEdit(voice.slug) } label: {
                    Image(systemName: "pencil").foregroundStyle(tint)
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Edit this voice (name, reference, emotion variants)")
                .accessibilityIdentifier("edit-voice")
                .accessibilityLabel("Edit Voice")
            }
            // Inside this List's rows the .borderlessButton menu is an
            // AppKit-backed popup that tints its template label itself, so
            // SwiftUI foreground/tint never reaches the glyph and it comes out
            // black-on-ink or not painted at all (ChatView's copy of that shape
            // works only because it isn't in a List). .button + .plain keeps
            // the label in SwiftUI's renderer, where the colour applies.
            Menu { voiceActions(voice) } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(tint)
                    .frame(width: 20, height: 22, alignment: .center)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain)
            .menuIndicator(.hidden).fixedSize()
            .help("More actions").accessibilityIdentifier("voice-menu")
            .accessibilityLabel("More Actions")
        }
        .fixedSize()
    }

    private func variantEmotionLabel(_ slug: String) -> String {
        guard let dash = slug.lastIndex(of: "-") else { return slug }
        return String(slug[slug.index(after: dash)...]).capitalized
    }

    private func toggleExpanded(_ slug: String) {
        if expandedBases.contains(slug) { expandedBases.remove(slug) } else { expandedBases.insert(slug) }
    }

    /// Open a voice in the Create Voice page's Edit mode (full page, not the modal
    /// sheet). A variant has no page of its own — it opens its base, where it's managed.
    private func openEdit(_ slug: String) {
        model.editingVoiceSlug = voiceBaseSlug(for: slug, in: model.voices) ?? slug
        sectionRaw = StudioSection.createVoice.rawValue
    }

    /// Shared action set for a voice — used by both the row's ⋯ overflow menu
    /// and its right-click context menu so they never drift apart.
    @ViewBuilder
    private func voiceActions(_ voice: VoiceMeta) -> some View {
        Button("Edit…") { openEdit(voice.slug) }
            .help("Edit this voice (name, recording, emotion versions)")
        Button(refPlayer.playingID == voice.slug ? "Stop Sample" : "Play Sample") {
            previewRef(voice)
        }
        .help("Play the reference audio for this voice")
        // Only for a voice Dialogue can't use. A preset pack is a speaker name
        // with no audio, and Dia2 conditions on audio — so the fix is to record
        // some, with the voice's own engine. Offered here rather than in the
        // Dialogue picker because it swaps the resident model, which the
        // Dialogue screen has just finished swapping the other way.
        if !model.voiceCapabilities(voice.slug).supports(.dia2) {
            Button(model.diaUpgradeSlug == voice.slug
                   ? "Making Dia-compatible…" : "Make Dia-compatible…") {
                makeDiaCompatible(voice.slug)
            }
            .disabled(model.diaUpgradeSlug != nil)
            .help("Record a reference clip with this voice's own engine so it "
                  + "can be used in Dialogue. Loads that engine — takes a minute.")
        }
        Button("Export…") { export(voice.slug) }
            .help("Export voice as a .gvoice pack")
        Button("Share…") { share(voice.slug) }
            .help("Send this voice as a .gvoice pack via AirDrop, Messages, or Mail")
        Divider()
        Button("Delete", role: .destructive) { pendingDeleteSlug = voice.slug }
            .help("Permanently delete this voice")
    }

    private var voiceList: [VoiceMeta] { model.voiceList }

    private typealias VoiceGroup = (base: VoiceMeta, variants: [VoiceMeta])

    @ViewBuilder
    private func groupRows(_ groups: [VoiceGroup]) -> some View {
        ForEach(groups, id: \.base.slug) { group in
            voiceRow(group.base, isVariant: false, variantCount: group.variants.count)
            // While searching, matched groups show their variants without
            // needing a chevron click — the match may BE a variant.
            if expandedBases.contains(group.base.slug) || !searchText.isEmpty {
                ForEach(group.variants, id: \.slug) { variant in
                    voiceRow(variant, isVariant: true, variantCount: 0)
                }
            }
        }
    }

    /// The user's voices and the untouched engine presets, each surviving the
    /// search filter: a group stays when its base or any variant matches by
    /// name or slug (case-insensitive substring).
    private var filteredShelves: (own: [VoiceGroup], bundled: [VoiceGroup]) {
        var groups = model.groupedVoiceList
        let query = searchText.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            func matches(_ v: VoiceMeta) -> Bool {
                v.name.localizedCaseInsensitiveContains(query)
                    || v.slug.localizedCaseInsensitiveContains(query)
            }
            groups = groups.filter { matches($0.base) || $0.variants.contains(where: matches) }
        }
        // An acted variant is an edit too: a preset that has grown one is the
        // user's, whatever its own meta.json says.
        // Asked of a cached set rather than of the filesystem: this runs on
        // every SwiftUI update, and `isBundled` walks the pack's directories.
        let bundledByLibrary = model.bundledVoiceSlugs
        let bundled = groups.filter {
            $0.variants.isEmpty && bundledByLibrary.contains($0.base.slug)
        }
        let bundledSlugs = Set(bundled.map(\.base.slug))
        return (groups.filter { !bundledSlugs.contains($0.base.slug) }, bundled)
    }

    /// Fire-and-forget: the model owns the progress flag, and the only thing
    /// coming back is a message worth showing in the library alert.
    private func makeDiaCompatible(_ slug: String) {
        Task {
            // An alert here would block the license sheet, which resumes this by itself.
            if let failure = await model.makeDiaCompatible(slug: slug), model.licensePromptBackend == nil {
                actionError = failure
            }
        }
    }

    private func export(_ slug: String) {
        do {
            exportDoc = DataDocument(data: try GVoice.export(slug, from: model.voices))
            exportName = slug
        } catch { actionError = model.describeAny(error) }
    }

    /// Export to a temp file, then hand it to the system share menu. Sharing
    /// needs a real file on disk (AirDrop transfers a file, not bytes), so
    /// unlike `export` this can't stop at a `DataDocument`.
    private func share(_ slug: String) {
        do {
            let data = try GVoice.export(slug, from: model.voices)
            SharePicker.present(try SharePicker.stage(data, filename: "\(slug).gvoice"))
        } catch { actionError = model.describeAny(error) }
    }

    private func delete(_ slug: String) {
        do {
            try model.voices.delete(slug)
            if model.selectedVoiceSlug == slug { model.selectedVoiceSlug = nil }
            model.voicesVersion += 1
        } catch { actionError = model.describeAny(error) }
    }

    private func importPacks(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        let failures = model.importPacks(from: urls)
        if !failures.isEmpty { actionError = failures.joined(separator: "\n") }
    }

    private func previewRef(_ voice: VoiceMeta) {
        guard let (_, refURL) = try? model.voices.get(voice.slug) else { return }
        refPlayer.toggle(id: voice.slug, url: refURL, focus: model.audioFocus)
    }

    private func migrateFromFolder(_ folderURL: URL) {
        guard folderURL.startAccessingSecurityScopedResource() else {
            actionError = "Could not access the selected folder."
            return
        }
        defer { folderURL.stopAccessingSecurityScopedResource() }

        var failures: [String] = []
        let fm = FileManager.default
        guard let subdirs = try? fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: [.isDirectoryKey]) else {
            actionError = "Could not read folder contents."
            return
        }
        for subdir in subdirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: subdir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let metaURL = subdir.appendingPathComponent("meta.json")
            let refURL = subdir.appendingPathComponent("ref.wav")
            guard fm.fileExists(atPath: metaURL.path), fm.fileExists(atPath: refURL.path) else { continue }
            do {
                let metaData = try Data(contentsOf: metaURL)
                let metaJSON = try JSONSerialization.jsonObject(with: metaData) as? [String: Any] ?? [:]
                let name = metaJSON["name"] as? String ?? subdir.lastPathComponent
                let refText = metaJSON["refText"] as? String ?? ""
                let refWav = try Data(contentsOf: refURL)
                _ = try model.voices.save(name: name, refWav: refWav, refText: refText)
            } catch {
                failures.append("\(subdir.lastPathComponent): \(model.describeAny(error))")
            }
        }
        model.voicesVersion += 1
        if !failures.isEmpty { actionError = failures.joined(separator: "\n") }
    }
}

/// The three ways to get a first voice — record, browse the free catalog, or
/// import a .gvoice pack. Shown by the sidebar's own empty state and reused
/// by Chat's empty state so a voiceless container isn't a dead end there too.
struct VoiceEmptyStateActions: View {
    @Environment(AppModel.self) private var model
    @AppStorage("studioSection") private var sectionRaw = StudioSection.studio.rawValue
    @State private var catalogPresented = false
    @State private var importerPresented = false
    @State private var actionError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                model.editingVoiceSlug = nil
                model.createVoiceSource = .record
                sectionRaw = StudioSection.createVoice.rawValue
            } label: {
                Label("Record a voice", systemImage: "mic")
            }
            Button { catalogPresented = true } label: {
                Label("Browse free voices", systemImage: "person.crop.circle.badge.plus")
            }
            Button { importerPresented = true } label: {
                Label("Import .gvoice", systemImage: "square.and.arrow.down")
            }
        }
        .fileImporter(isPresented: $importerPresented,
                      allowedContentTypes: [.gvoice, .zip],
                      allowsMultipleSelection: true) { result in
            importPacks(result)
        }
        .sheet(isPresented: $catalogPresented) {
            VoiceCatalogView()
                .environment(model)
        }
        .alert("Voice Library", isPresented: .init(get: { actionError != nil },
                                                    set: { if !$0 { actionError = nil } })) {
            Button("OK") { actionError = nil }
        } message: { Text(actionError ?? "") }
    }

    private func importPacks(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        let failures = model.importPacks(from: urls)
        if !failures.isEmpty { actionError = failures.joined(separator: "\n") }
    }
}

/// Tiny animated equalizer — three accent bars bobbing at staggered rates,
/// echoing the EQ mark in the GLOAM.FM lockup. Shown in a voice row's play
/// button while that voice's sample is playing, so "now playing" reads as
/// motion, not just a swapped icon.
struct EqualizerBars: View {
    var color: Color = Brand.accent

    // Per-bar (rest height, peak height, beat duration) — different durations
    // keep the bars out of sync so the motion feels organic.
    private let bars: [(min: CGFloat, max: CGFloat, dur: Double)] = [
        (4, 12, 0.52), (8, 14, 0.38), (3, 10, 0.64),
    ]
    @State private var animating = false

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(bars.indices, id: \.self) { i in
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: 2.5, height: animating ? bars[i].max : bars[i].min)
                    .animation(
                        .easeInOut(duration: bars[i].dur).repeatForever(autoreverses: true),
                        value: animating)
            }
        }
        .frame(width: 14, height: 14)
        .onAppear { animating = true }
        .accessibilityHidden(true)
    }
}
