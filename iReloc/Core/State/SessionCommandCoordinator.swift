import Foundation

/// Serializes replacement requests on the view model's actor. Cancelling a request
/// never cancels the transport teardown that the next request may still need.
@MainActor
final class SessionCommandCoordinator {
    enum StartResult: Equatable {
        case started(UUID)
        case superseded
        case routeNotFound
        case failed
    }

    private(set) var currentID = UUID()
    private var draining = false
    private var replacing = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var recovery: (() -> Void)?

    var hasDeferredRecovery: Bool { recovery != nil }

    func owns(_ id: UUID) -> Bool {
        currentID == id && !Task.isCancelled
    }

    /// The caller takes ownership of the next session or of explicit stop recovery.
    func invalidate() {
        advance()
        replacing = false
        recovery = nil
    }

    private func advance() {
        currentID = UUID()
        resumeWaiter()
    }

    private func resumeWaiter() {
        let previous = waiter
        waiter = nil
        previous?.resume()
    }

    func drain(
        _ stop: @escaping @Sendable () async -> Void,
        finished: @escaping () -> Void,
        recoverIfAbandoned: (() -> Void)?
    ) {
        draining = true
        recovery = recoverIfAbandoned
        Task { @MainActor in
            await stop()
            draining = false
            finished()
            resumeWaiter()
            recoverIfNeeded()
        }
    }

    private func beginReplacement() -> UUID {
        advance()
        replacing = true
        return currentID
    }

    /// A confirmed URL must supersede a waiting shortcut before its task gets a turn.
    func enqueueReplacement(_ action: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let request = beginReplacement()
        return Task { @MainActor in
            if owns(request) { await action() }
            // Cancellation or an early return can leave the switch without a successor.
            guard currentID == request else { return }
            replacing = false
            recoverIfNeeded()
        }
    }

    func replace(prepare: () -> Void, start: () -> Bool) async -> StartResult {
        guard !Task.isCancelled else { return .superseded }
        let request = beginReplacement()
        prepare()
        if draining {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    guard draining, owns(request) else {
                        continuation.resume()
                        return
                    }
                    waiter = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, self.currentID == request else { return }
                    self.resumeWaiter()
                }
            }
        }
        guard currentID == request else { return .superseded }
        replacing = false
        guard !Task.isCancelled else {
            recoverIfNeeded()
            return .superseded
        }
        guard start() else {
            recoverIfNeeded()
            return .failed
        }
        // A successful synchronous start assigns the new session's operation ID.
        recovery = nil
        return .started(currentID)
    }

    private func recoverIfNeeded() {
        guard !draining, !replacing, let recovery else { return }
        self.recovery = nil
        recovery()
    }
}
