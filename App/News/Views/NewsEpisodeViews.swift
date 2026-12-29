import NewsKit
import SwiftUI

struct MakingView: View {
    let news: NewsCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Making").font(.newsMasthead)
            if let playable = news.maker?.playable {
                Button("Play while making") { news.maker?.playAvailable() }
                    .accessibilityIdentifier("news-play-progressive")
                Text(playable.title).foregroundStyle(.secondary)
            }
            if let error = news.maker?.error { Text(error).foregroundStyle(.orange) }
            let jobs = news.maker?.jobs ?? []
            if jobs.isEmpty {
                Text("No episodes in the queue.").foregroundStyle(.secondary)
            }
            ForEach(jobs.reversed()) { job in
                VStack(alignment: .leading, spacing: 6) {
                    Text(title(job)).font(.headline)
                    if let recovery = job.recoveryMessage { Text(recovery).foregroundStyle(.secondary) }
                    status(job)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("news-making")
    }

    private func title(_ job: NewsJob) -> String {
        switch job.request {
        case .story(let id, _, _, _): news.story(id)?.title ?? "Story"
        case .briefing(let seconds, _): "\(seconds / 60)-minute briefing"
        }
    }

    @ViewBuilder private func status(_ job: NewsJob) -> some View {
        switch job.state {
        case .ready:
            if let episode = news.heard?.episodes.first(where: { $0.id == job.id }) {
                Button("Play") { news.playEpisode(episode) }.accessibilityIdentifier("news-making-play")
            } else { Text("Finished").foregroundStyle(.secondary) }
        case .cancelled, .failed:
            if case .failed(let message) = job.state { Text(message).foregroundStyle(.orange) }
            else { Text("Cancelled").foregroundStyle(.secondary) }
            Button("Retry") { news.maker?.retry(jobID: job.id) }
                .accessibilityIdentifier("news-making-retry")
        case .queued, .fetching, .summarizing, .rendering:
            switch job.state {
            case .queued: Text("Queued")
            case .fetching: Text("Fetching stories…")
            case .summarizing: Text("Preparing the script…")
            case .rendering(let completed, let total):
                ProgressView(value: Double(completed), total: Double(total)) {
                    Text("Rendering \(completed) of \(total)")
                }
            default: EmptyView()
            }
            Button("Cancel", role: .cancel) { news.maker?.cancel(jobID: job.id) }
                .accessibilityIdentifier("news-making-cancel")
        }
    }
}

struct HeardView: View {
    let news: NewsCoordinator
    @State private var filter: HeardEpisode.Kind?
    @State private var search = ""
    @State private var pendingDelete: HeardEpisode?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Heard").font(.newsMasthead)
            Picker("Episode kind", selection: $filter) {
                Text("All").tag(nil as HeardEpisode.Kind?)
                Text("Briefings").tag(Optional(HeardEpisode.Kind.briefing))
                Text("Stories").tag(Optional(HeardEpisode.Kind.story))
            }
            .pickerStyle(.segmented)
            TextField("Search episodes", text: $search).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("news-heard-search")
            let episodes = (news.heard?.episodes ?? []).filter { episode in
                (filter == nil || episode.kind == filter) && (
                    search.isEmpty || ([episode.title] + episode.chapters.compactMap(\.outlet)
                        + episode.chapters.map(\.title)).contains { $0.localizedStandardContains(search) })
            }
            if episodes.isEmpty { Text("No matching episodes.").foregroundStyle(.secondary) }
            ForEach(episodes) { episode in
                HStack {
                    Button { news.playEpisode(episode) } label: {
                        HStack(spacing: 12) {
                            NewsArtwork(episode: episode, news: news, size: 50)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(episode.title).font(.newsHeadline)
                                Text(episode.createdAt, format: .dateTime.month().day())
                                    .font(.caption).foregroundStyle(Brand.fgDim)
                            }
                            Image(systemName: "play.circle").foregroundStyle(Brand.accent)
                                .accessibilityHidden(true)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play \(episode.title)")
                    .accessibilityIdentifier("news-heard-play-" + episode.id.uuidString)
                    Spacer()
                    if episode.containsAISummary { Text("AI summary").foregroundStyle(.secondary) }
                    if episode.isIncomplete { Text("Incomplete").foregroundStyle(.secondary) }
                    Button {
                        perform { try news.heard?.star(episode.id, starred: !episode.starred) }
                    } label: {
                        Label(episode.starred ? "Unstar" : "Star", systemImage: episode.starred ? "star.fill" : "star")
                            .labelStyle(.iconOnly)
                    }
                    Button(role: .destructive) { pendingDelete = episode } label: {
                        Label("Move to Trash", systemImage: "trash").labelStyle(.iconOnly)
                    }
                }
                .frame(minHeight: 44)
                Divider()
            }
            if let heard = news.heard {
                Text("\(ByteCountFormatter.string(fromByteCount: heard.storedBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: heard.maxBytes, countStyle: .file)) used")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("news-heard")
        .confirmationDialog("Move episode to Trash?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { episode in
            Button("Move to Trash", role: .destructive) {
                perform {
                    if news.player?.episode?.id == episode.id { news.player?.unload() }
                    try news.heard?.delete(episode.id)
                }
                pendingDelete = nil
            }
        }
    }

    private func perform(_ body: () throws -> Void) {
        do { try body() }
        catch { news.actionError = error.localizedDescription }
    }
}

struct WhoReadsView: View {
    @Bindable var news: NewsCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Who reads").font(.largeTitle.bold())
            if news.mainVoice == nil { NewsNeedsModel() }
            voicePicker("Main voice", selection: $news.mainVoiceChoice)
            if let requested = news.mainVoiceChoice, requested != news.mainVoice?.slug {
                Text("The selected main voice is unavailable. Using \(news.mainVoice?.name ?? "no voice").")
                    .foregroundStyle(.secondary)
            }
            ForEach(news.followedTopics) { topic in
                voicePicker(topic.name, selection: Binding(
                    get: { topic.voiceSlug },
                    set: { news.store.setTopicVoice($0, topicID: topic.id) }
                ))
                if let voice = news.topicVoice(topic.id) {
                    Text("Reads as \(voice.name)").foregroundStyle(.secondary)
                }
            }
            let slugs = [news.mainVoice?.slug].compactMap { $0 }
                + news.followedTopics.compactMap { news.topicVoice($0.id)?.slug }
            switch news.voiceResolution(slugs) {
            case .success(let backend): Label("Speech backend: \(backend.rawValue)", systemImage: "checkmark.circle")
            case .failure(let conflict):
                Label(conflict.message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).accessibilityIdentifier("news-voice-conflict")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("news-voices")
    }

    private func voicePicker(_ name: String, selection: Binding<String?>) -> some View {
        Picker(name, selection: selection) {
            Text("Automatic").tag(nil as String?)
            if let selected = selection.wrappedValue, !news.voiceChoices.contains(where: { $0.slug == selected }) {
                Text("Unavailable voice").tag(Optional(selected))
            }
            ForEach(news.voiceChoices, id: \.slug) { voice in Text(voice.name).tag(Optional(voice.slug)) }
        }
    }
}

struct NewsSettingsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("News settings").font(.largeTitle.bold())
            Text("Heard keeps up to 5 GB of episodes. Played episodes can be removed after 14 days or when space is needed. Starred and unplayed episodes are protected.")
            Text("News refreshes followed sites and fetches eligible articles. Summaries and speech run on this Mac. Episodes stay in your private News library.")
        }
    }
}

/// How far in, how long, and a slider to move.
struct NewsProgress: View {
    let player: NewsPlayer
    let identifier: String

    var body: some View {
        HStack(spacing: 10) {
            time(player.position, label: "Played")
            Slider(value: Binding(get: { player.position }, set: { player.seek($0) }),
                   in: 0...max(0.01, player.duration)) { Text("Episode position") }
                .labelsHidden().controlSize(.small)
                .disabled(player.duration <= 0)
                .accessibilityIdentifier(identifier)
            time(player.duration, label: "Length")
        }
    }

    private func time(_ seconds: Double, label: String) -> some View {
        Text(NewsPlayer.clock(seconds))
            .font(.caption.monospacedDigit()).foregroundStyle(Brand.fgDim)
            .fixedSize().accessibilityLabel(label + " " + NewsPlayer.clock(seconds))
    }
}

/// What's playing from News, along the bottom of the window in every section.
struct NewsMiniPlayer: View {
    let news: NewsCoordinator
    let player: NewsPlayer

    var body: some View {
        if let episode = player.episode {
            HStack(spacing: 14) {
                Button {
                    if player.isPlaying || player.isWaiting { player.pause() } else { player.play() }
                } label: {
                    Label(player.isPlaying || player.isWaiting ? "Pause" : "Play",
                          systemImage: player.isPlaying || player.isWaiting ? "pause.fill" : "play.fill")
                        .labelStyle(.iconOnly)
                }
                .accessibilityIdentifier("news-mini-toggle")
                Button { news.showsPlayer = true } label: {
                    HStack(spacing: 9) {
                        NewsArtwork(episode: episode, news: news, size: 36)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(episode.title).font(.headline).lineLimit(1)
                            if player.isWaiting { Text("Finishing the next story…").font(.caption) }
                            else if let chapter = player.currentChapter, chapter.title != episode.title {
                                Text(chapter.title).font(.caption).foregroundStyle(Brand.fgDim).lineLimit(1)
                            }
                        }
                    }
                }
                .buttonStyle(.plain).accessibilityIdentifier("news-open-player")
                .frame(minWidth: 140, maxWidth: 300, alignment: .leading)
                NewsProgress(player: player, identifier: "news-mini-seek").frame(maxWidth: .infinity)
                Button { player.skip(-15) } label: { Label("Back 15 seconds", systemImage: "gobackward.15").labelStyle(.iconOnly) }
                Button { player.skip(15) } label: { Label("Forward 15 seconds", systemImage: "goforward.15").labelStyle(.iconOnly) }
                Button { player.unload() } label: { Label("Close player", systemImage: "xmark").labelStyle(.iconOnly) }
                    .buttonStyle(.borderless).help("Stop and close")
                    .accessibilityIdentifier("news-mini-close")
            }
            .padding(.horizontal, 18).frame(minHeight: 54)
            .background(Brand.ink2)
            .overlay(alignment: .top) { Divider() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("news-mini-player")
        }
    }
}

struct NewsPlayerView: View {
    let news: NewsCoordinator
    let player: NewsPlayer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .top, spacing: 16) {
                if let episode = player.episode {
                    NewsArtwork(episode: episode, news: news, size: 96)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(player.episode?.title ?? "News player")
                        .font(.system(.title, design: .serif, weight: .semibold))
                    if let outlet = player.currentChapter?.outlet {
                        Text(outlet).font(.callout).foregroundStyle(Brand.fgDim)
                    }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let episode = player.episode {
                if episode.isIncomplete { Text("Incomplete episode").foregroundStyle(.secondary) }
                if episode.containsAISummary { Text("Contains AI summaries").foregroundStyle(.secondary) }
                if player.isWaiting { Text("Finishing the next story…").foregroundStyle(.secondary) }
                if let error = player.error { Text(error).foregroundStyle(.orange) }
                NewsProgress(player: player, identifier: "news-player-seek")
                HStack {
                    Button { player.previousChapter() } label: { Label("Previous chapter", systemImage: "backward.end.fill").labelStyle(.iconOnly) }
                    Button { player.skip(-15) } label: { Label("Back 15 seconds", systemImage: "gobackward.15").labelStyle(.iconOnly) }
                    Button(player.isPlaying || player.isWaiting ? "Pause" : "Play") {
                        if player.isPlaying || player.isWaiting { player.pause() } else { player.play() }
                    }
                    .accessibilityIdentifier("news-player-toggle")
                    Button { player.skip(15) } label: { Label("Forward 15 seconds", systemImage: "goforward.15").labelStyle(.iconOnly) }
                    Button { player.nextChapter() } label: { Label("Next chapter", systemImage: "forward.end.fill").labelStyle(.iconOnly) }
                    Spacer()
                    Picker("Speed", selection: Binding(get: { player.rate }, set: { player.setRate($0) })) {
                        ForEach([0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { speed in
                            Text(speed.formatted() + "×").tag(speed)
                        }
                    }
                    .fixedSize()
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(episode.chapters) { chapter in
                            Button { player.seek(Double(chapter.startFrame) / Double(episode.sampleRate)) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(chapter.title)
                                    Text([chapter.outlet, chapter.voiceSlug, chapter.contentLabel]
                                        .compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(24).frame(width: 560, height: 420)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("news-player")
    }
}
