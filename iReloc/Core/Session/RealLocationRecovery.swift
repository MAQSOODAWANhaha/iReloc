import Foundation

@MainActor
protocol RealLocationSource: AnyObject {
    func requestAndStart()
    func pulseForAccessoryLock(requestSingleFix: Bool)
    func stop()
}

extension LiveCoreLocationMonitor: RealLocationSource {}

/// Checks that the device reports its own position again after a session ends.
/// It owns the state, both timers and the only transitions between them.
@MainActor
final class RealLocationRecovery {
    enum Phase: Equatable {
        case idle
        /// `since` is nil while the session is still closing or permission is missing.
        /// Only a fix from after that moment can confirm the recovery.
        case checking(since: Date?, offersGuide: Bool)
        /// The check gave up. A later device fix dismisses the notice without reporting success.
        case timedOut(at: Date)
        case restored
    }

    enum Event: Equatable {
        case started
        case ended(LocationSessionDiagnostics.RecoveryResult)
        /// Nothing more belongs to the ended session. A timeout keeps it open for a retry.
        case closed
    }

    typealias Sleep = @Sendable (TimeInterval) async -> Void

    private(set) var phase: Phase = .idle {
        willSet { if phase != newValue { onPhaseWillChange?() } }
    }
    var onPhaseWillChange: (() -> Void)?
    var onEvent: ((Event) -> Void)?

    var isChecking: Bool {
        if case .checking = phase { return true }
        return false
    }
    var needsGuide: Bool {
        switch phase {
        case .checking(_, let offersGuide): return offersGuide
        case .timedOut: return true
        case .idle, .restored: return false
        }
    }
    var hasTimedOut: Bool {
        if case .timedOut = phase { return true }
        return false
    }

    private let source: RealLocationSource
    private let sleep: Sleep
    private var task: Task<Void, Never>?

    init(source: RealLocationSource, sleep: @escaping Sleep = {
        try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
    }) {
        self.source = source
        self.sleep = sleep
    }

    deinit { task?.cancel() }

    /// Shows the check as in progress. Call `verify` once the session has closed.
    func begin() {
        endAttempt(.cancelled)
        phase = .checking(since: nil, offersGuide: false)
    }

    /// A guide already asks for fresh readings, so it only needs a deadline.
    func verify(permissionBlocked: Bool, guided: Bool) {
        guard isChecking else { return }
        endAttempt(.cancelled)
        onEvent?(.started)
        guard !permissionBlocked else {
            onEvent?(.ended(.restricted))
            return
        }
        phase = .checking(since: Date(), offersGuide: false)
        run { recovery in
            if guided {
                guard await recovery.wait(25) else { return }
            } else {
                // Let the void NMEA, the link reset and the tunnel close flush first.
                guard await recovery.wait(0.65) else { return }
                // A fresh internal fix makes `locationd` drop the cached accessory one.
                recovery.source.requestAndStart()
                recovery.source.pulseForAccessoryLock(requestSingleFix: true)
                guard await recovery.wait(3.5) else { return }
                recovery.source.pulseForAccessoryLock(requestSingleFix: true)
                guard await recovery.wait(3.5) else { return }
                recovery.offerGuide()
                guard await recovery.wait(15) else { return }
            }
            recovery.expire()
        }
    }

    /// Stay in progress, but wait for permission before another attempt.
    func suspendForPermission() {
        guard isChecking else { return }
        endAttempt(.restricted)
        phase = .checking(since: nil, offersGuide: false)
    }

    func cancel(_ result: LocationSessionDiagnostics.RecoveryResult = .cancelled) {
        endAttempt(result)
        phase = .idle
        onEvent?(.closed)
    }

    /// Returns true when this fix completes the check. The caller reports it, then closes the session.
    func accept(fixAt timestamp: Date) -> Bool {
        switch phase {
        case .checking(let since?, _) where timestamp >= since:
            phase = .restored
            source.stop()
            run { recovery in
                guard await recovery.wait(4) else { return }
                recovery.phase = .idle
            }
            return true
        case .timedOut(let date) where timestamp >= date:
            // The monitor may belong to the diagnostics screen, so leave it running.
            phase = .idle
            onEvent?(.closed)
            return false
        default:
            return false
        }
    }

    /// The device clock moved back, so no new fix could pass the recorded start.
    func clockMovedBack(to now: Date) {
        switch phase {
        case .checking(.some, let offersGuide): phase = .checking(since: now, offersGuide: offersGuide)
        case .timedOut: phase = .timedOut(at: now)
        case .checking, .idle, .restored: break
        }
    }

    func isAhead(of now: Date) -> Bool {
        switch phase {
        case .checking(let since?, _): return since > now
        case .timedOut(let date): return date > now
        case .checking, .idle, .restored: return false
        }
    }

    private func offerGuide() {
        guard case .checking(let since, _) = phase else { return }
        phase = .checking(since: since, offersGuide: true)
    }

    private func expire() {
        source.stop()
        // Set the final state first. The handler can close the guide that shows it.
        phase = .timedOut(at: Date())
        onEvent?(.ended(.timeout))
    }

    /// Also cancels the notice timer, the only other task that can be running.
    private func endAttempt(_ result: LocationSessionDiagnostics.RecoveryResult) {
        task?.cancel()
        task = nil
        guard case .checking(.some, let offersGuide) = phase else { return }
        phase = .checking(since: nil, offersGuide: offersGuide)
        onEvent?(.ended(result))
    }

    private func run(_ operation: @escaping @MainActor (RealLocationRecovery) async -> Void) {
        task?.cancel()
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            await operation(self)
        }
    }

    private func wait(_ seconds: TimeInterval) async -> Bool {
        await sleep(seconds)
        return !Task.isCancelled
    }
}
