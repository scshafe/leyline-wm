import Foundation
import LeylineModel

/// Only the observation lane advances this state. The resident's single retry
/// timer owns all reads, including initial application AX failures and settle.
struct ProjectionRecovery {
    private struct Desktop: Equatable {
        let topology: [JSONValue]
        let contexts: [JSONValue]
        let members: [Int64]
        init(_ snapshot: ProjectionWorldSnapshot) {
            topology = snapshot.topology
            contexts = snapshot.spaceContexts
            members = snapshot.windows.compactMap { $0.at(path: "window_id")?.intValue }.sorted()
        }
    }
    private var previous: Desktop?
    private var transient: String?

    static func isTransient(_ code: String) -> Bool {
        code.split(separator: ":").contains("-25204") || code.split(separator: ":").first == "ax_read_deadline_exceeded"
    }

    mutating func observe(event: String, snapshot: ProjectionWorldSnapshot, health: AccessibilityObserverHealth) -> String? {
        let failures = [snapshot.observation["world_failure_code"]?.stringValue,
                        snapshot.observation["failure_code"]?.stringValue, health.degradedReason].compactMap { $0 }
        if let fault = failures.first(where: Self.isTransient) { transient = fault }
        else if WorldEvent.sweep.contains(event) { transient = nil }
        switch event {
        case "wake_recovery", "topology_changed", "space_changed", "window_space_changed":
            previous = Desktop(snapshot)
        case "explicit_recovery" where previous != nil:
            let current = Desktop(snapshot)
            previous = previous == current && snapshot.observation["world_complete"] == .bool(true) ? nil : current
        default: break
        }
        return transient ?? (previous == nil ? nil : "desktop_settling")
    }
}

/// One delayed window-server comparison per activity burst. The check runs on
/// the observation lane, never calls AX and never schedules another check.
final class WindowMembershipCheck: @unchecked Sendable {
    static let delayMilliseconds = 350
    private let lock = NSLock()
    private var ticket: UInt64 = 0
    private var pending = false
    private let schedule: @Sendable (@escaping @Sendable () -> Void) -> Void
    init(schedule: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) { self.schedule = schedule }
    func cancel() { lock.withLock { ticket &+= 1; pending = false } }
    func activity(_ check: @escaping @Sendable () -> Void) {
        let token: UInt64? = lock.withLock {
            guard !pending else { return nil }
            pending = true
            return ticket
        }
        guard let token else { return }
        schedule { [weak self] in
            guard let self else { return }
            let current = self.lock.withLock {
                guard self.ticket == token else { return false }
                self.pending = false
                return true
            }
            if current { check() }
        }
    }
}
