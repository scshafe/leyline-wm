import Foundation
import LeylineModel

/// DispatchWorkItem cancellation is thread-safe; the immutable holder lets the
/// cancellation callback cross lanes without relaxing Swift concurrency checks.
private final class UnsettledRetryDeadline: @unchecked Sendable {
    let item: DispatchWorkItem
    init(_ operation: @escaping @Sendable () -> Void) { item = DispatchWorkItem(block: operation) }
    func cancel() { item.cancel() }
}

/// @canonical unsettled_retry -- the one timer that keeps an owed layout from being
/// forgotten. While a cause is reported it asks for a fresh read of the desktop after
/// a wait that starts at 100 ms, doubles to a cap and never ends by itself. The cap is
/// 5 seconds while the cause is urgent (a start is waiting, or the desktop cannot be
/// read) and 60 seconds while only a layout pass is owed on a readable, running
/// desktop. A genuine external event restarts the wait from 100 ms. With no cause it
/// holds no timer, so a settled desktop is never polled.
///
/// The cause is a level, not an edge: the owner reports it for every committed world,
/// and nothing here remembers a request. One read is in flight at a time: the next
/// wait starts only when the attempt reports that it finished.
/// See `docs/contracts/convergence-and-recovery.md`.
final class ResidentUnsettledRetry: @unchecked Sendable {
    typealias Schedule = @Sendable (UInt64, @escaping @Sendable () -> Void) -> (@Sendable () -> Void)
    /// Reads the desktop again and reports once, on any queue, when it is done: true
    /// when it read, false when it held instead because an interaction or a layout
    /// pass was in progress and reading would have cancelled it.
    typealias Attempt = @Sendable (_ cause: String, _ attempt: Int, _ finished: @escaping @Sendable (Bool) -> Void) -> Void

    static let firstDelayMilliseconds: UInt64 = 100
    static let delayCapMilliseconds: UInt64 = 5_000
    static let relaxedDelayCapMilliseconds: UInt64 = 60_000
    private static let attemptLimit = 10
    static func delayMilliseconds(attempt: Int, urgent: Bool = true) -> UInt64 {
        let cap = urgent ? delayCapMilliseconds : relaxedDelayCapMilliseconds
        guard attempt > 0 else { return firstDelayMilliseconds }
        guard attempt < attemptLimit else { return cap }
        return min(cap, firstDelayMilliseconds << UInt64(attempt))
    }

    private let lock = NSLock()
    private let schedule: Schedule
    private let attemptRead: Attempt
    private var cause: String?
    private var urgent = true
    private var attempt = 0
    private var serial: UInt64 = 0
    private var pendingSerial: UInt64?
    private var pendingCancel: (@Sendable () -> Void)?
    private var running = false
    private var restartAfterRun = false
    private var attemptsSinceSettled: Int64 = 0
    private var reads: Int64 = 0
    private var holds: Int64 = 0

    init(schedule: Schedule? = nil, attempt: @escaping Attempt) {
        let deadlines = DispatchQueue(label: "leylined.unsettled.retry")
        self.schedule = schedule ?? { milliseconds, operation in
            let deadline = UnsettledRetryDeadline(operation)
            deadlines.asyncAfter(deadline: .now() + .milliseconds(Int(milliseconds)), execute: deadline.item)
            return { deadline.cancel() }
        }
        attemptRead = attempt
    }

    /// Report the current level. `cause` nil means nothing is owed: the timer is
    /// cancelled and the wait resets. `externalEvent` marks a world the desktop itself
    /// produced, which restarts the wait from its first delay. A cause that becomes
    /// urgent shortens a relaxed wait already pending.
    func update(cause: String?, urgent: Bool = true, externalEvent: Bool) {
        lock.lock()
        guard let cause else {
            let cancel = pendingCancel
            self.cause = nil; attempt = 0; attemptsSinceSettled = 0; pendingSerial = nil; pendingCancel = nil; restartAfterRun = running
            lock.unlock(); cancel?(); return
        }
        let escalated = urgent && !self.urgent
        self.cause = cause; self.urgent = urgent
        var cancel: (@Sendable () -> Void)?
        if externalEvent || escalated {
            cancel = pendingCancel
            pendingSerial = nil; pendingCancel = nil
            if externalEvent { attempt = 0; restartAfterRun = running }
        }
        if pendingSerial == nil && !running { armLocked() } else { lock.unlock() }
        cancel?()
    }

    var snapshot: JSONValue {
        lock.lock(); defer { lock.unlock() }
        return .object(["cause": cause.map(JSONValue.string) ?? .null, "attempt": .int(Int64(attempt)),
            "urgent": .bool(urgent), "pending": .bool(pendingSerial != nil), "reading": .bool(running),
            "next_delay_milliseconds": cause == nil ? .null : .int(Int64(Self.delayMilliseconds(attempt: attempt, urgent: urgent))),
            "delay_cap_milliseconds": .int(Int64(urgent ? Self.delayCapMilliseconds : Self.relaxedDelayCapMilliseconds)),
            "attempts_since_settled": .int(attemptsSinceSettled), "read_count": .int(reads), "hold_count": .int(holds)])
    }

    /// Caller holds the lock; this releases it before handing work to the scheduler.
    private func armLocked() {
        serial &+= 1
        let ticket = serial, delay = Self.delayMilliseconds(attempt: attempt, urgent: urgent)
        pendingSerial = ticket
        lock.unlock()
        let cancel = schedule(delay) { [weak self] in self?.fire(ticket) }
        lock.lock()
        if pendingSerial == ticket { pendingCancel = cancel; lock.unlock() } else { lock.unlock(); cancel() }
    }

    private func fire(_ ticket: UInt64) {
        lock.lock()
        guard pendingSerial == ticket, let cause, !running else { lock.unlock(); return }
        pendingSerial = nil; pendingCancel = nil; running = true; restartAfterRun = false
        attemptsSinceSettled &+= 1
        let number = attempt
        lock.unlock()
        attemptRead(cause, number) { [weak self] read in self?.finished(read: read) }
    }

    private func finished(read: Bool) {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        if read { reads += 1 } else { holds += 1 }
        // A hold backs off like a read: the wait is for the desktop, and an interaction
        // that lasts a minute is not asked about ten times a second.
        attempt = restartAfterRun || cause == nil ? 0 : min(attempt + 1, Self.attemptLimit)
        restartAfterRun = false
        if cause != nil && pendingSerial == nil { armLocked() } else { lock.unlock() }
    }
}
