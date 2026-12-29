import EngineKit
import Foundation
import NewsKit
import Observation

struct NewsMakingError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor @Observable
final class NewsMaker {
    private(set) var jobs: [NewsJob]
    private(set) var playable: HeardEpisode?
    private(set) var error: String?
    private weak var news: NewsCoordinator?
    private let heard: HeardStore
    private let player: NewsPlayer
    private let text: NewsTextPreparer
    private let available: (NewsJob) -> Set<String>
    private let synthesize: (String, String, String, String) async throws -> SynthesisResult
    private let queueURL: URL
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var render: Task<Void, Never>?
    private var runningID: UUID?

    init(news: NewsCoordinator, heard: HeardStore, player: NewsPlayer, text: NewsTextPreparer,
         available: @escaping (NewsJob) -> Set<String>,
         synthesize: @escaping (String, String, String, String) async throws -> SynthesisResult) throws {
        self.news = news
        self.heard = heard
        self.player = player
        self.text = text
        self.available = available
        self.synthesize = synthesize
        queueURL = try news.store.storage.workingFile(named: "queue.json")
        do { jobs = try JSONDecoder().decode([NewsJob].self, from: Data(contentsOf: queueURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { jobs = [] }
    }

    func recover() throws {
        let next = try jobs.map { job in
            if case .rendering(let complete, let total) = job.state, complete == total,
               heard.episodes.contains(where: { $0.id == job.id }) {
                return try job.reducing(.finish)
            }
            return try job.reducing(.recover(availableBackends: available(job)))
        }
        if jobs != next { try persist(next) }
        sweepAbandonedWork()
        start()
    }

    func enqueue(_ job: NewsJob) throws {
        guard !jobs.contains(where: { $0.id == job.id }) else { return }
        try persist(jobs + [job])
        start()
    }

    func cancel(jobID: UUID) {
        do {
            try update(jobID, .cancel)
            if runningID == jobID { render?.cancel() }
        } catch { self.error = error.localizedDescription }
    }

    func retry(jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        do {
            try update(jobID, .retry(availableBackends: available(job)))
            if player.episode?.id == jobID {
                player.unload()
                if runningID != jobID { removeWork(jobID) }
            }
            start()
        } catch { self.error = error.localizedDescription }
    }

    func playAvailable() {
        guard let playable, let directory = try? workDirectory(playable.id) else { return }
        if player.episode?.id != playable.id { player.loadProgressive(playable, directory: directory) }
        player.play()
    }

    func shutdown() {
        worker?.cancel()
        render?.cancel()
    }

    private func start() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            defer { worker = nil }
            while let job = jobs.first(where: { $0.state == .queued }), !Task.isCancelled {
                runningID = job.id
                let task = Task { await make(job) }
                render = task
                await task.value
                render = nil
                runningID = nil
                if jobs.first(where: { $0.id == job.id })?.state == .queued, error != nil { return }
            }
        }
    }

    private func make(_ job: NewsJob) async {
        guard let news else { return }
        let id = job.id
        let metadata = episodeInfo(job, news: news)
        let sampleRate = 24_000
        do {
            try update(id, .fetch(availableBackends: available(job)))
            guard jobs.first(where: { $0.id == id })?.state == .fetching else {
                removeWork(id)
                return
            }
            try heard.prepareToMake(estimatedBytes: metadata.estimate, protecting: player.episode?.id)
            try update(id, .summarize)
            let prepared = try await text.prepare(job.request, news: news)
            try Task.checkCancellation()
            guard !prepared.isEmpty else { throw NewsMakingError("There are no eligible stories in this episode.") }
            let directory = try workDirectory(id)
            removeWork(id)
            let writer = try ProgressiveEpisodeWriter(directory: directory, sampleRate: sampleRate)
            try update(id, .render(completed: 0, total: prepared.count))
            var state: CommittedEpisodeState?
            var hasSummary = false
            for (index, segment) in prepared.enumerated() {
                try Task.checkCancellation()
                let samples: [Float]
                var chapter: NewsEpisodeChapter?
                switch segment.audio {
                case .speech(let content, let voice):
                    var speech: [Float] = []
                    for chunk in Self.chunks(content) {
                        let result = try await synthesize(chunk, voice, job.backendID, segment.language ?? "auto")
                        try Task.checkCancellation()
                        speech += NewsAudioAssembler.resample(result.samples, from: result.sampleRate, to: sampleRate)
                    }
                    guard !speech.isEmpty else { throw NewsMakingError("The speech model returned no audio.") }
                    samples = speech
                    if let story = segment.story {
                        chapter = NewsEpisodeChapter(id: story.id, title: story.title, outlet: segment.outlet,
                                                     voiceSlug: voice, sourceID: story.sourceID,
                                                     contentLabel: segment.label)
                    }
                case .silence(let seconds):
                    samples = NewsAudioAssembler.silence(seconds: seconds, sampleRate: sampleRate)
                case .chime(let seconds):
                    let chime = NewsAudioAssembler.chime(sampleRate: sampleRate)
                    samples = chime + NewsAudioAssembler.silence(
                        seconds: max(0, seconds - Double(chime.count) / Double(sampleRate)), sampleRate: sampleRate)
                }
                if !samples.isEmpty {
                    let frames = (state?.committedFrames ?? 0) + Int64(samples.count)
                    if frames * 4 > metadata.estimate {
                        try heard.prepareToMake(estimatedBytes: frames * 4, protecting: player.episode?.id)
                    }
                    state = try writer.append(samples: samples, chapter: chapter)
                }
                try update(id, .render(completed: index + 1, total: prepared.count))
                hasSummary = hasSummary || segment.label == "AI summary"
                if let state, !state.chapters.isEmpty {
                    playable = metadata.episode(id: id, state: state, summary: hasSummary)
                }
            }
            guard let state else { throw NewsMakingError("No audio was rendered.") }
            // The state is committed before encoding and before the library publishes the episode.
            let encoding = Task.detached(priority: .utility) {
                try ProgressiveEpisodeWriter(directory: directory, sampleRate: sampleRate)
                    .finalize(to: directory.appendingPathComponent("episode.m4a"))
            }
            let audio = try await withTaskCancellationHandler {
                try await encoding.value
            } onCancel: {
                encoding.cancel()
            }
            try Task.checkCancellation()
            let episode = metadata.episode(id: id, state: state, summary: hasSummary)
            try heard.save(episode, audioAt: audio.url, protecting: player.episode?.id)
            do { try update(id, .finish) }
            catch {
                // Heard already owns the episode. Keep the completed render
                // state so launch recovery can reconcile the published file.
                self.error = error.localizedDescription
            }
            if metadata.kind == .briefing { news.store.recordBriefing(at: news.now) }
            playable = nil
            // The player may still be consuming the working file during handoff.
            if player.episode?.id != id { removeWork(id) }
        } catch {
            if !Task.isCancelled {
                do { try update(id, .fail(error.localizedDescription)) }
                catch { self.error = error.localizedDescription }
            }
            if player.episode?.id == id { player.finishProgressive() }
            else { removeWork(id) }
            playable = nil
        }
    }

    private func workDirectory(_ id: UUID) throws -> URL {
        guard let news else { throw NewsMakingError("The News library closed.") }
        return try news.store.storage.workingFile(named: "episode-" + id.uuidString)
    }

    private func removeWork(_ id: UUID) {
        if let directory = try? workDirectory(id) { try? FileManager.default.removeItem(at: directory) }
    }

    private func sweepAbandonedWork() {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: queueURL.deletingLastPathComponent(), includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return }
        for item in items {
            let name = item.lastPathComponent
            guard name.hasPrefix("episode-"), let id = UUID(uuidString: String(name.dropFirst(8))),
                  name == "episode-" + id.uuidString else { continue }
            // Recovery restarts rendering from the persisted request.
            removeWork(id)
        }
    }

    private func update(_ id: UUID, _ event: NewsJob.Event) throws {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        var next = jobs
        next[index] = try next[index].reducing(event)
        try persist(next)
    }

    private func persist(_ next: [NewsJob]) throws {
        try JSONEncoder().encode(next).write(to: queueURL, options: .atomic)
        jobs = next
        error = nil
    }

    private struct EpisodeInfo {
        let kind: HeardEpisode.Kind
        let title: String
        let created: Date
        let stories: [String]
        let estimate: Int64

        func episode(id: UUID, state: CommittedEpisodeState, summary: Bool) -> HeardEpisode {
            HeardEpisode(id: id, kind: kind, title: title, createdAt: created,
                         sourceStoryIDs: stories, chapters: state.chapters,
                         sampleRate: state.sampleRate, duration: state.duration, containsAISummary: summary)
        }
    }

    private func episodeInfo(_ job: NewsJob, news: NewsCoordinator) -> EpisodeInfo {
        switch job.request {
        case .story(let id, _, _, _):
            EpisodeInfo(kind: .story, title: news.story(id)?.title ?? "Story", created: news.now,
                        stories: [id], estimate: 600 * 96_000)
        case .briefing(let seconds, let plan):
            EpisodeInfo(kind: .briefing, title: "News briefing", created: news.now,
                        stories: plan.storyIDs, estimate: Int64(seconds + 60) * 96_000)
        }
    }

    private static func chunks(_ text: String) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace)
        return stride(from: 0, to: words.count, by: 140).map { start in
            words[start..<min(start + 140, words.count)].joined(separator: " ")
        }
    }
}
