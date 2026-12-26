import Foundation

@MainActor
protocol AudioFocusClient: AnyObject {
    func loseAudioFocus()
}

struct AudioFocusToken: Equatable {
    fileprivate let id = UUID()
}

@MainActor
final class AudioFocusCoordinator {
    private weak var current: (any AudioFocusClient)?
    private var token: AudioFocusToken?

    func isAvailable(to client: any AudioFocusClient) -> Bool {
        current == nil || current === client
    }

    func acquire(client: any AudioFocusClient) -> AudioFocusToken {
        if current === client, let token { return token }
        let previous = current
        let next = AudioFocusToken()
        current = client
        token = next
        previous?.loseAudioFocus()
        return next
    }

    func release(token: AudioFocusToken) {
        guard self.token == token else { return }
        current = nil
        self.token = nil
    }
}
