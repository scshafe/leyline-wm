import Foundation
import LeylineModel

/// @canonical window_set_aside -- which window a failed layout pass can be blamed
/// on, and when repeated blame sets that window aside so the rest of the layout can
/// finish. Blame needs evidence that names the window: a frame the pass read back
/// away from its target, or a setter error that carries the window's ID. A race, a
/// fence, a lost authority or an application's own size constraint blames nothing.
///
/// A window is set aside only after `strikeLimit` blamed passes in a row spread over
/// at least `graceNanos`, so an application that is slow to answer at launch is
/// retried, not given up on. One window refusing is told apart from a desktop on
/// which nothing lands: a window earns its first strike only in a pass where another
/// target did land, or where it was the only target.
struct ResidentWindowFaults: Sendable {
    struct Fault: Equatable, Sendable {
        let windowID: Int64
        let pid: Int64
        let reason: String
    }

    static let strikeLimit = 3
    /// The resume bound of the convergence contract: past it the window is given up on.
    static let graceNanos: UInt64 = 5_000_000_000
    static let capacity = 64
    static let setterFailurePrefixes = ["ax_size_issue_failed:", "ax_position_issue_failed:"]

    private struct Record: Sendable {
        var strikes: Int
        let firstNanos: UInt64
    }
    private var records: [String: Record] = [:]
    let graceNanos: UInt64

    init(graceNanos: UInt64 = ResidentWindowFaults.graceNanos) { self.graceNanos = graceNanos }

    struct Blame: Equatable, Sendable {
        /// The pass produced evidence about individual windows at all.
        let attributable: Bool
        let windows: Set<String>
        /// Something else in the pass landed, or the window was the only target.
        let controlled: Bool
    }

    /// The AX error of a setter that got no answer in time. It says the application
    /// was slow, which a busy desktop makes true of every application at once.
    static let setterTimedOut = "-25204"

    static func blame(reason: String, requested: [String: Frame], landed: [String: Frame]) -> Blame {
        let none = Blame(attributable: false, windows: [], controlled: false)
        func onTarget(_ id: String) -> Bool {
            guard let target = requested[id], let frame = landed[id] else { return false }
            return Geometry.frameEq(target, frame, tol: ResidentEffector.landedTolerance)
        }
        if let prefix = setterFailurePrefixes.first(where: reason.hasPrefix) {
            guard let marker = reason.range(of: ":window=", options: .backwards) else { return none }
            let id = String(reason[marker.upperBound...])
            guard requested[id] != nil, marker.lowerBound >= reason.index(reason.startIndex, offsetBy: prefix.count) else { return none }
            let code = String(reason[reason.index(reason.startIndex, offsetBy: prefix.count)..<marker.lowerBound])
            guard Int32(code) != nil, !onTarget(id) else { return none }
            // An error the application returned is its own answer about this window.
            // A setter that timed out needs another window that did land in the same
            // pass, or to be the only target.
            let answered = code != setterTimedOut
            return Blame(attributable: true, windows: [id],
                controlled: answered || requested.count == 1 || requested.keys.contains { $0 != id && onTarget($0) })
        }
        // Only the read the port makes of every target after its last write is
        // evidence. Until then a frame may be one a notification delivered before
        // that window was written, and a window with no frame was never reached.
        guard reason == "targeted_evidence_timeout", !requested.isEmpty,
              requested.keys.allSatisfy({ landed[$0] != nil }) else { return none }
        let missed = Set(requested.keys.filter { !onTarget($0) })
        guard !missed.isEmpty else { return none }
        return Blame(attributable: true, windows: missed, controlled: requested.count == 1 || missed.count < requested.count)
    }

    /// An operator start tries every window again from nothing.
    mutating func reset() { records.removeAll() }

    /// Every window stands at its target: nothing is owed a strike.
    mutating func passVerified() { records.removeAll() }

    /// Record one failed layout pass. Returns the windows to set aside now.
    mutating func passFailed(reason: String, requested: [String: Frame], landed: [String: Frame],
                             pids: [String: Int64], now: UInt64, setterFailures: [String: String] = [:]) -> [Fault] {
        // A batch preserves a separate first-strike check and reason per
        // window. Neither an adjacent refusal nor a cancellation is a control.
        let reasons = setterFailures.values.contains(reason) ? Array(setterFailures.values) : [reason]
        var evidence: [String: (controlled: Bool, reason: String)] = [:]
        for failure in reasons {
            let blame = Self.blame(reason: failure, requested: requested, landed: landed)
            for id in blame.windows { evidence[id] = (blame.controlled, failure) }
        }
        guard !evidence.isEmpty else { return [] }
        var kept: [String: Record] = [:]
        var faults: [Fault] = []
        for id in evidence.keys.sorted() {
            guard let item = evidence[id], let window = Int64(id), let pid = pids[id], pid > 0 else { continue }
            let key = "\(pid):\(id)"
            var record: Record
            if let prior = records[key] { record = prior; record.strikes += 1 }
            else if item.controlled { record = Record(strikes: 1, firstNanos: now) }
            else { continue }
            if record.strikes >= Self.strikeLimit, now >= record.firstNanos, now - record.firstNanos >= graceNanos {
                faults.append(Fault(windowID: window, pid: pid, reason: item.reason))
            } else { kept[key] = record }
        }
        // A window this pass did not blame landed or was not a target: its run ended.
        records = kept
        while records.count > Self.capacity, let oldest = records.min(by: { $0.value.firstNanos < $1.value.firstNanos }) {
            records.removeValue(forKey: oldest.key)
        }
        return faults
    }

    var snapshot: JSONValue {
        .object(JSONObject(unordered: records.mapValues { .object(["strikes": .int(Int64($0.strikes)),
            "first_uptime_ns": .int(Int64(clamping: $0.firstNanos))]) }))
    }
}
