import AVFAudio
import EngineKit
import Foundation
import MediaPlayer
import Observation
import StudioKit

@MainActor @Observable
final class NewsPlayer: NSObject, AVAudioPlayerDelegate, AudioFocusClient {
    private(set) var episode: HeardEpisode?
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var rate: Double = 1
    private(set) var isPlaying = false
    private(set) var isWaiting = false
    private(set) var error: String?

    var chapters: [NewsEpisodeChapter] { episode?.chapters ?? [] }
    var currentChapter: NewsEpisodeChapter? {
        chapters.last { chapterStart($0) <= position }
    }

    @ObservationIgnored private let focus: AudioFocusCoordinator
    @ObservationIgnored private let heard: HeardStore
    @ObservationIgnored private let systemMedia: Bool
    @ObservationIgnored var didFinishEpisode: ((HeardEpisode) -> Void)?
    @ObservationIgnored private var token: AudioFocusToken?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var reader: ProgressiveEpisodeReader?
    @ObservationIgnored private var base: TimeInterval = 0
    @ObservationIgnored private var wantsPlayback = false
    @ObservationIgnored private var streamEnded = false
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var nextSave = Date.distantPast
    @ObservationIgnored private var commands: [(MPRemoteCommand, Any)] = []

    init(focus: AudioFocusCoordinator, heard: HeardStore, systemMedia: Bool = true) {
        self.focus = focus
        self.heard = heard
        self.systemMedia = systemMedia
    }

    func load(_ episode: HeardEpisode) {
        if self.episode?.id == episode.id, reader == nil { return }
        unload()
        self.episode = episode
        duration = episode.duration
        position = clamp(episode.position)
        do { try installFinal(episode, position: position) }
        catch { setError(error) }
        installCommands()
    }

    func loadProgressive(_ episode: HeardEpisode, directory: URL) {
        if self.episode?.id == episode.id { return }
        unload()
        self.episode = episode
        duration = 0
        reader = ProgressiveEpisodeReader(directory: directory)
        refresh()
        startPoll()
        installCommands()
    }

    func finishProgressive() {
        streamEnded = true
        if var item = episode, reader != nil {
            item.isIncomplete = true
            episode = item
        }
        if isWaiting {
            pause()
            updateNowPlaying()
        }
    }

    func unload() {
        pause()
        stopPlayer()
        poll?.cancel()
        poll = nil
        if let reader, let episode, streamEnded {
            try? heard.releaseWorkingAudio(reader.directory, for: episode.id)
        }
        reader = nil
        episode = nil
        error = nil
        position = 0
        duration = 0
        streamEnded = false
        removeCommands()
        releaseFocus()
    }

    func play() {
        guard episode != nil else { return }
        if position >= duration, duration > 0, reader == nil || streamEnded {
            seek(0)
        }
        error = nil
        wantsPlayback = true
        takeFocus()
        refresh()
        startPoll()
    }

    func pause() {
        samplePosition()
        player?.pause()
        isPlaying = false
        isWaiting = false
        wantsPlayback = false
        persistPosition()
        updateNowPlaying()
        if reader == nil || streamEnded {
            poll?.cancel()
            poll = nil
        }
    }

    func loseAudioFocus() {
        pause()
        if systemMedia { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
        releaseFocus()
    }

    func seek(_ seconds: Double) {
        guard seconds.isFinite, episode != nil else { return }
        position = clamp(seconds)
        if reader != nil { stopPlayer() }
        else { player?.currentTime = position }
        refresh()
        persistPosition()
    }

    func skip(_ seconds: Double) { seek(position + seconds) }

    /// 0:07, 3:45, 1:02:09.
    nonisolated static func clock(_ seconds: Double) -> String {
        let whole = seconds.isFinite ? max(0, Int(seconds)) : 0
        let (hours, minutes, rest) = (whole / 3600, whole / 60 % 60, whole % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    func setRate(_ rate: Double) {
        guard rate.isFinite else { return }
        self.rate = max(0.75, min(2, rate))
        player?.rate = Float(self.rate)
        updateNowPlaying()
    }

    func previousChapter() {
        let starts = chapters.map(chapterStart)
        guard let current = starts.lastIndex(where: { $0 <= position }) else { seek(0); return }
        if position - starts[current] > 3 { seek(starts[current]) }
        else { seek(current > 0 ? starts[current - 1] : 0) }
    }

    func nextChapter() {
        if let next = chapters.first(where: { chapterStart($0) > position + 0.001 }) {
            seek(chapterStart(next))
        }
    }

    func chapterStart(_ chapter: NewsEpisodeChapter) -> Double {
        Double(chapter.startFrame) / Double(max(1, episode?.sampleRate ?? 1))
    }

    private func refresh() {
        guard let episode else { return }
        samplePosition()
        do {
            if let reader {
                if let finalized = heard.episodes.first(where: { $0.id == episode.id }) {
                    try installFinal(finalized, position: position)
                    self.reader = nil
                    try? heard.releaseWorkingAudio(reader.directory, for: episode.id)
                } else {
                    let snapshot: ProgressiveAudioSnapshot
                    do { snapshot = try reader.snapshot() }
                    catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                        isWaiting = wantsPlayback && !streamEnded
                        return
                    }
                    var updated = episode
                    updated.chapters = snapshot.state.chapters
                    updated.sampleRate = snapshot.state.sampleRate
                    updated.duration = snapshot.state.duration
                    if updated != episode { self.episode = updated }
                    duration = updated.duration
                    if wantsPlayback, player == nil { try installRange(snapshot) }
                }
            } else if player == nil, wantsPlayback {
                try installFinal(episode, position: position)
            }
            if wantsPlayback, let player, !isPlaying, position < duration {
                takeFocus()
                guard player.play() else { throw PlaybackError.unavailable }
                isPlaying = true
                isWaiting = false
            } else if wantsPlayback, player == nil, !streamEnded, reader != nil {
                isWaiting = true
            }
            if wantsPlayback, position >= duration, duration > 0, reader == nil || streamEnded {
                completePlayback()
            } else if reader == nil, isPlaying, Date.now >= nextSave {
                persistPosition()
            }
            updateNowPlaying()
        } catch { setError(error) }
    }

    private func installRange(_ snapshot: ProgressiveAudioSnapshot) throws {
        let sampleRate = snapshot.state.sampleRate
        let from = min(snapshot.state.committedFrames, Int64((position * Double(sampleRate)).rounded()))
        guard from < snapshot.state.committedFrames else { return }
        let samples = try snapshot.read(fromFrame: from, maxFrames: sampleRate * 15)
        guard !samples.isEmpty else { return }
        let wav = WAVEncoder.encode(pcm16: PCM16.data(from: samples), sampleRate: sampleRate)
        let audio = try AVAudioPlayer(data: wav)
        install(audio, base: Double(from) / Double(sampleRate), offset: 0)
    }

    private func installFinal(_ episode: HeardEpisode, position: Double) throws {
        let audio = try AVAudioPlayer(contentsOf: heard.audioURL(for: episode.id))
        let handoff = player.flatMap { $0.isPlaying ? base + $0.currentTime : nil } ?? position
        self.episode = episode
        duration = episode.duration
        self.position = min(clamp(handoff), audio.duration)
        install(audio, base: 0, offset: self.position)
    }

    private func install(_ audio: AVAudioPlayer, base: Double, offset: Double) {
        stopPlayer()
        audio.delegate = self
        audio.enableRate = true
        audio.rate = Float(rate)
        audio.currentTime = offset
        self.base = base
        player = audio
    }

    private func startPoll() {
        guard poll == nil else { return }
        poll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self else { return }
                self.refresh()
            }
        }
    }

    private func stopPlayer() {
        player?.delegate = nil
        player?.stop()
        player = nil
        isPlaying = false
    }

    private func clamp(_ seconds: Double) -> Double { max(0, min(duration, seconds)) }

    private func samplePosition() {
        if let player, player.isPlaying { position = clamp(base + player.currentTime) }
    }

    private func persistPosition() {
        guard reader == nil, let episode else { return }
        try? heard.setPosition(episode.id, seconds: position)
        nextSave = .now.addingTimeInterval(5)
    }

    private func completePlayback() {
        position = duration
        pause()
        if reader == nil, let episode {
            try? heard.markPlayed(episode.id)
            didFinishEpisode?(episode)
        }
    }

    private func setError(_ error: Error) {
        pause()
        releaseFocus()
        self.error = error.localizedDescription
    }

    private func takeFocus() {
        if token == nil { token = focus.acquire(client: self) }
    }

    private func releaseFocus() {
        if let token { focus.release(token: token) }
        token = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.player, ObjectIdentifier(current) == id else { return }
            guard flag else { self.setError(PlaybackError.unavailable); return }
            if self.reader == nil {
                self.completePlayback()
            } else {
                self.position = self.clamp(self.base + current.duration)
                self.stopPlayer()
                self.refresh()
            }
        }
    }

    var nowPlayingInfo: [String: Any] {
        guard let episode else { return [:] }
        return [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyAlbumTitle: currentChapter?.title ?? "News",
            MPMediaItemPropertyArtist: [currentChapter?.outlet, currentChapter?.voiceSlug].compactMap { $0 }.joined(separator: " · "),
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0
        ]
    }

    private func updateNowPlaying() {
        guard systemMedia, token != nil else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    private func installCommands() {
        guard systemMedia else { return }
        let remote = MPRemoteCommandCenter.shared()
        add(remote.playCommand) { $0.play() }
        add(remote.pauseCommand) { $0.pause() }
        add(remote.togglePlayPauseCommand) { $0.wantsPlayback ? $0.pause() : $0.play() }
        add(remote.previousTrackCommand) { $0.previousChapter() }
        add(remote.nextTrackCommand) { $0.nextChapter() }
        remote.skipBackwardCommand.preferredIntervals = [15]
        remote.skipForwardCommand.preferredIntervals = [15]
        add(remote.skipBackwardCommand) { $0.skip(-15) }
        add(remote.skipForwardCommand) { $0.skip(15) }
        commands.append((remote.changePlaybackPositionCommand,
                         remote.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = event.positionTime
            Task { @MainActor [weak self] in
                guard let self, self.focus.isAvailable(to: self) else { return }
                self.seek(time)
            }
            return .success
        }))
    }

    private func add(_ command: MPRemoteCommand, action: @escaping @MainActor @Sendable (NewsPlayer) -> Void) {
        commands.append((command, command.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.focus.isAvailable(to: self) else { return }
                action(self)
            }
            return .success
        }))
    }

    private func removeCommands() {
        guard systemMedia else { return }
        for (command, target) in commands { command.removeTarget(target) }
        commands.removeAll()
        if focus.isAvailable(to: self) {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
        }
    }

    private enum PlaybackError: LocalizedError {
        case unavailable
        var errorDescription: String? { "News audio could not play." }
    }
}
