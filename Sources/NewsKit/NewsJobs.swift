import Foundation

/// The host persists each returned job before starting the work described by its state.
public struct NewsJob: Codable, Equatable, Identifiable, Sendable {
    public enum StoryLength: String, Codable, Sendable {
        case whole
        case oneMinute = "1m"
        case twoMinutes = "2m"
        case fiveMinutes = "5m"
    }

    public enum Request: Codable, Equatable, Sendable {
        case story(storyID: String, length: StoryLength, voiceID: String, language: String? = nil)
        case briefing(seconds: Int, plan: BriefingPlan)
    }

    public enum State: Codable, Equatable, Sendable {
        case queued, fetching, summarizing
        case rendering(completed: Int, total: Int)
        case ready, cancelled
        case failed(String)

        fileprivate var isTerminal: Bool {
            switch self {
            case .ready, .cancelled, .failed: true
            case .queued, .fetching, .summarizing, .rendering: false
            }
        }
    }

    public enum Event: Sendable {
        /// Recheck model readiness when a queued job actually starts.
        case fetch(availableBackends: Set<String>)
        case summarize
        case render(completed: Int, total: Int)
        case finish, cancel
        case fail(String)
        /// Include only backends whose model is currently available to the host.
        case recover(availableBackends: Set<String>)
        case retry(availableBackends: Set<String>)
    }

    public enum TransitionError: Error, Equatable, Sendable { case invalidTransition, invalidProgress }

    public let id: UUID
    public let request: Request
    public let backendID: String
    public private(set) var state: State
    public private(set) var recoveryMessage: String?

    public init(id: UUID, request: Request, backendID: String) {
        self.id = id
        self.request = request
        self.backendID = backendID
        self.state = .queued
    }

    public func reducing(_ event: Event) throws -> NewsJob {
        var next = self
        switch (state, event) {
        case (.queued, .fetch(let available)):
            next.state = available.contains(backendID) ? .fetching : .failed(unavailableMessage)
            next.recoveryMessage = nil
        case (.fetching, .summarize):
            next.state = .summarizing
        case (.fetching, .render(let completed, let total)),
             (.summarizing, .render(let completed, let total)),
             (.rendering, .render(let completed, let total)):
            guard total > 0, (0...total).contains(completed) else { throw TransitionError.invalidProgress }
            if case let .rendering(previous, originalTotal) = state,
               total != originalTotal || completed < previous { throw TransitionError.invalidProgress }
            next.state = .rendering(completed: completed, total: total)
        case let (.rendering(completed, total), .finish) where completed == total:
            next.state = .ready
        case (_, .cancel) where !state.isTerminal:
            next.state = .cancelled
        case (_, .fail(let message)) where !state.isTerminal:
            next.state = .failed(message)
        case (_, .recover(let available)):
            guard !state.isTerminal else { return self }
            if !available.contains(backendID) {
                next.state = .failed(unavailableMessage)
                next.recoveryMessage = nil
            } else if state != .queued {
                next.state = .queued
                next.recoveryMessage = "Making was interrupted. This episode is queued to resume."
            }
        case (.failed, .retry(let available)), (.cancelled, .retry(let available)):
            next.state = available.contains(backendID) ? .queued : .failed(unavailableMessage)
            next.recoveryMessage = nil
        default:
            throw TransitionError.invalidTransition
        }
        return next
    }

    private var unavailableMessage: String {
        "The saved speech backend “\(backendID)” is unavailable. Restore its model to retry this episode."
    }
}
