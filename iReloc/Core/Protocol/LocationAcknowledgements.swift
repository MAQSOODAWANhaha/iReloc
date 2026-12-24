import Foundation

/// The UI receives throttled cumulative counts. Confirmation instead requires two
/// acknowledged location messages from the current subscription, target and authorization.
final class LocationAcknowledgements: @unchecked Sendable {
    /// A pending recovery can retain this generation until its deadline. The ledger
    /// writes the second ACK time once, under the same lock used by the reader.
    final class Generation: @unchecked Sendable {
        private let lock: NSLock
        fileprivate var secondAckAt: TimeInterval?

        fileprivate init(lock: NSLock) { self.lock = lock }

        var readyAt: TimeInterval? { lock.withLock { secondAckAt } }
    }

    struct Status {
        let total: Int
        let readyAt: TimeInterval?
        let generation: Generation?
        let lastAckAt: TimeInterval?

        var ready: Bool { readyAt != nil }

        /// Both directions must be current. The older one expires first.
        func trafficDeadline(lastSendAt: TimeInterval?, at now: TimeInterval,
                             within limit: TimeInterval) -> TimeInterval? {
            guard ready, let lastAckAt, let lastSendAt, now >= lastAckAt, now >= lastSendAt else { return nil }
            let deadline = min(lastAckAt, lastSendAt) + limit
            return now < deadline ? deadline : nil
        }
    }

    private let lock = NSLock()
    private var subscriptionID: UUID?
    private var generation: Generation
    private var generationCount = 0
    private var lastAckAt: TimeInterval?
    private var runCount = 0

    init() { generation = Generation(lock: lock) }

    var total: Int {
        lock.lock()
        defer { lock.unlock() }
        return runCount
    }

    /// Called once on the session's serial queue, before any reconnect attempts.
    func beginRun() {
        lock.lock()
        defer { lock.unlock() }
        runCount = 0
        subscriptionID = nil
        advanceGeneration()
    }

    /// Repeated requests may change the sentence mix without breaking the subscription.
    @discardableResult
    func setSubscribed(_ subscribed: Bool) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        if subscribed != (subscriptionID != nil) {
            subscriptionID = subscribed ? UUID() : nil
            advanceGeneration()
        }
        return subscriptionID
    }

    /// Target or authorization changed. Keep the subscription identity so that a
    /// queued start callback cannot erase packets already acknowledged in the new window.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        advanceGeneration()
    }

    private func advanceGeneration() {
        generation = Generation(lock: lock)
        generationCount = 0
        lastAckAt = nil
    }

    func generationForPacket() -> Generation {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    /// An in-flight ACK still counts for the run even if its target changed.
    @discardableResult
    func acknowledge(_ packetGeneration: Generation, at time: TimeInterval? = nil) -> Int {
        lock.lock()
        defer { lock.unlock() }
        runCount += 1
        if subscriptionID != nil, packetGeneration === generation {
            lastAckAt = time ?? LocationDiagnosticClock.now
            if generationCount < 2 {
                generationCount += 1
                if generationCount == 2 { generation.secondAckAt = lastAckAt }
            }
        }
        return runCount
    }

    func hasAcknowledgements(for id: UUID?) -> Bool {
        status(for: id).ready
    }

    /// Count and eligibility must describe the same instant even under concurrent ACKs.
    func status(for id: UUID?) -> Status {
        lock.lock()
        defer { lock.unlock() }
        let current = id != nil && id == subscriptionID ? generation : nil
        return Status(total: runCount, readyAt: current?.secondAckAt, generation: current,
                      lastAckAt: current == nil ? nil : lastAckAt)
    }
}
