import Foundation

/// The UI receives throttled cumulative counts. Confirmation instead requires two
/// acknowledged location messages from the current subscription, target and authorization.
final class LocationAcknowledgements: @unchecked Sendable {
    private let lock = NSLock()
    private var subscriptionID: UUID?
    private var generation: UInt64 = 0
    private var generationCount = 0
    private var runCount = 0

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
        generation &+= 1
        generationCount = 0
    }

    func generationForPacket() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    /// An in-flight ACK still counts for the run even if its target changed.
    @discardableResult
    func acknowledge(_ packetGeneration: UInt64) -> Int {
        lock.lock()
        defer { lock.unlock() }
        runCount += 1
        if subscriptionID != nil, packetGeneration == generation {
            generationCount = min(generationCount + 1, 2)
        }
        return runCount
    }

    func hasAcknowledgements(for id: UUID?) -> Bool {
        status(for: id).ready
    }

    /// Count and eligibility must describe the same instant even under concurrent ACKs.
    func status(for id: UUID?) -> (total: Int, ready: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (runCount, id != nil && id == subscriptionID && generationCount >= 2)
    }
}
