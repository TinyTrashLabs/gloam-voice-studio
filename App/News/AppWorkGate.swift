import Foundation
import StudioKit

enum WorkOwner: String, Codable, Sendable {
    case studio, chat, dialogue, article, api, news
}

struct WorkSnapshot: Equatable, Sendable {
    let owner: WorkOwner
    let operation: String
}

struct WorkGateSnapshot: Equatable, Sendable {
    let current: WorkSnapshot?
    let queued: [WorkSnapshot]
}

enum AppWorkGateError: Error, Equatable, Sendable {
    case reentrant
}

private enum AppWorkGateTaskContext {
    @TaskLocal static var heldGateIDs: Set<UUID> = []
}

/// Serializes the app's memory-heavy model calls without holding a permit
/// across network, storage, downloads, or user interaction.
actor AppWorkGate {
    private struct Waiter {
        let id: UUID
        let work: WorkSnapshot
        let continuation: CheckedContinuation<Void, Error>
    }

    private let id = UUID()
    private var current: WorkSnapshot?
    private var waiters: [Waiter] = []
    private var pendingRegistration: Set<UUID> = []
    private var cancelledWaiters: Set<UUID> = []

    func snapshot() -> WorkGateSnapshot {
        WorkGateSnapshot(current: current, queued: waiters.map(\.work))
    }

    func withPermit<T: Sendable>(
        owner: WorkOwner,
        operation: String,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        guard !AppWorkGateTaskContext.heldGateIDs.contains(id) else {
            throw AppWorkGateError.reentrant
        }
        try await acquire(WorkSnapshot(owner: owner, operation: operation))
        defer { release() }
        try Task.checkCancellation()
        var held = AppWorkGateTaskContext.heldGateIDs
        held.insert(id)
        return try await AppWorkGateTaskContext.$heldGateIDs.withValue(held) {
            try await body()
        }
    }

    private func acquire(_ work: WorkSnapshot) async throws {
        try Task.checkCancellation()
        guard current != nil else {
            current = work
            return
        }
        let waiterID = UUID()
        pendingRegistration.insert(waiterID)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                pendingRegistration.remove(waiterID)
                if Task.isCancelled || cancelledWaiters.remove(waiterID) != nil {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: waiterID, work: work, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancel(waiterID) }
        }
    }

    private func cancel(_ waiterID: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == waiterID }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        } else if pendingRegistration.contains(waiterID) {
            cancelledWaiters.insert(waiterID)
        }
    }

    private func release() {
        current = nil
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            if cancelledWaiters.remove(next.id) != nil {
                next.continuation.resume(throwing: CancellationError())
                continue
            }
            current = next.work
            next.continuation.resume()
            return
        }
    }
}

extension AppWorkGate: ModelWorkPermitting {
    func withModelPermit<T: Sendable>(
        owner: String,
        operation: String,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try await withPermit(
            owner: WorkOwner(rawValue: owner) ?? .api,
            operation: operation,
            body)
    }
}
