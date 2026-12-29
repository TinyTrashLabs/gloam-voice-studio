import Foundation

public enum RetentionPlan: Equatable, Sendable {
    case remove([String])
    case insufficientSpace(required: Int64, availableAfterPrune: Int64)
}

public enum Retention {
    public struct Item: Sendable {
        public let id: String
        public let createdAt: Date
        /// Nil for unplayed or partially played episodes.
        public let playedAt: Date?
        public let bytes: Int64
        public let starred: Bool

        public init(id: String, createdAt: Date, playedAt: Date?, bytes: Int64, starred: Bool) {
            self.id = id
            self.createdAt = createdAt
            self.playedAt = playedAt
            self.bytes = max(0, bytes)
            self.starred = starred
        }
    }

    /// Age is measured from creation. Quota eviction uses the last completed play date.
    /// Input is the Heard index, with one row per episode. Byte counts are decimal bytes.
    public static func plan(
        items: [Item], now: Date, maxAge: TimeInterval = 14 * 86_400,
        maxBytes: Int64 = 5_000_000_000, pendingBytes: Int64 = 0
    ) -> RetentionPlan {
        let cutoff = now.addingTimeInterval(-max(0, maxAge))
        let pending = max(0, pendingBytes)
        var room = max(0, maxBytes)
        var expired: [Item] = []
        var played: [Item] = []
        for item in items {
            if item.starred || item.playedAt == nil {
                guard item.bytes <= room else {
                    return .insufficientSpace(required: pending, availableAfterPrune: 0)
                }
                room -= item.bytes
            } else if item.createdAt <= cutoff {
                expired.append(item)
            } else {
                played.append(item)
            }
        }
        guard pending <= room else { return .insufficientSpace(required: pending, availableAfterPrune: room) }
        room -= pending

        expired.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        played.sort { ($0.playedAt!, $0.createdAt, $0.id) < ($1.playedAt!, $1.createdAt, $1.id) }
        // Keep the newest suffix that fits. Subtracting from free space avoids
        // overflowing an Int64 for the combined size of the index and pending audio.
        var removeThrough = played.endIndex
        while removeThrough > 0 {
            let newest = played[removeThrough - 1]
            guard newest.bytes <= room else { break }
            room -= newest.bytes
            removeThrough -= 1
        }
        return .remove(expired.map(\.id) + played.prefix(removeThrough).map(\.id))
    }
}
