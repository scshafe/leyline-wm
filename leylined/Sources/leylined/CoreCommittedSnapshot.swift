import Foundation
import LeylineModel

/// An immutable observation of one committed transition. A revision may never
/// be paired with a later read of `worldState` when handing work to AppKit.
struct CoreCommittedSnapshot: Equatable, Sendable {
    let revision: UInt64
    let world: JSONValue
    let receiptUptimeNs: UInt64

    var borderPlan: BorderPlan { BorderProjection.plan(world: world) }
}

/// World-state facts the resident reads at every boundary, spelled once.
extension JSONValue {
    /// The event that produced this world state; "" when it names none.
    var worldEvent: String { at(path: "event")?.stringValue ?? "" }
    /// Management is on unless the state says otherwise.
    var managementEnabled: Bool { at(path: "management_enabled")?.boolValue != false }
    /// Displays the topology lists without a usable frame, by display UUID. AppKit
    /// supplies that frame separately from the display list, so a listed display
    /// can lack one; nothing can be laid out on it until it arrives.
    var displaysWithoutUsableFrame: [String] {
        (at(path: "topology")?.arrayValue ?? [])
            .filter { $0.at(path: "usable_frame_known")?.boolValue != true }
            .map { $0.at(path: "display_id")?.stringValue ?? "" }
    }
    /// @canonical world_complete -- the one readiness definition the planner, the
    /// effector, the lifecycle and the controls share: the observation claims a
    /// complete world and every listed display has a usable frame. Nil when the
    /// observation made no claim.
    var worldComplete: Bool? {
        at(path: "observation.world_complete")?.boolValue.map { $0 && displaysWithoutUsableFrame.isEmpty }
    }
    /// The condition that makes the world incomplete, by name; nil when it is
    /// complete or the observation made no claim. Diagnostics report this instead
    /// of the bare flag, so a `world_incomplete` refusal names what was missing.
    var worldIncompleteCause: String? {
        guard let observed = at(path: "observation.world_complete")?.boolValue else { return nil }
        if !observed {
            return at(path: "observation.world_failure_code")?.stringValue
                ?? at(path: "observation.failure_code")?.stringValue ?? "observation_incomplete"
        }
        return displaysWithoutUsableFrame.first.map { "display_usable_frame_unknown:display=\($0)" }
    }
    private static let isolationFields = ["isolated_display_ids", "isolated_pids", "isolated_window_ids"]
    var isolatedScope: String? {
        Self.isolationFields.first { at(path: "observation." + $0)?.arrayValue?.isEmpty == false }
    }

    func isolationChanged(from previous: JSONValue) -> Bool {
        Self.isolationFields.contains { key in
            let path = "observation." + key
            return (previous.at(path: path)?.arrayValue ?? []) != (at(path: path)?.arrayValue ?? [])
        }
    }

    /// A window record that is eligible, on a visible enabled Space and still present.
    var isLiveEnabledWindow: Bool {
        at(path: "eligible")?.boolValue == true && at(path: "space_visible")?.boolValue == true
            && at(path: "space_enabled")?.boolValue == true
            && at(path: "minimized")?.boolValue != true && at(path: "destroyed")?.boolValue != true
    }
    /// The focused window stands on an OFF, hidden or unidentified Space, so ordinary
    /// window chords stay with its application. No focus, or an unmanaged window on an
    /// enabled visible Space, is not this.
    var focusOutsideManagedSpaces: Bool {
        guard let focus = at(path: "focus"), focus.objectValue != nil else { return false }
        return focus.at(path: "space_enabled")?.boolValue != true || focus.at(path: "space_visible")?.boolValue != true
    }
}

/// The sole bounded bridge from authoritative commits to presentation. There is
/// at most one executing render and one pending latest snapshot. The executor
/// must enqueue asynchronously; observation and authority never wait for it.
final class CorePresentationMailbox: @unchecked Sendable {
    typealias Executor = @Sendable (@escaping @Sendable () -> Void) -> Void
    private let lock = NSLock()
    private let execute: Executor
    private let present: @Sendable (CoreCommittedSnapshot) -> Void
    private var latest: CoreCommittedSnapshot?
    private var pending: CoreCommittedSnapshot?
    private var scheduled = false
    private var replaced: UInt64 = 0

    init(execute: @escaping Executor,
         present: @escaping @Sendable (CoreCommittedSnapshot) -> Void) {
        self.execute = execute
        self.present = present
    }

    func submit(_ snapshot: CoreCommittedSnapshot) {
        lock.lock()
        if let latest, snapshot.revision <= latest.revision {
            lock.unlock()
            return
        }
        latest = snapshot
        if pending != nil { replaced &+= 1 }
        pending = snapshot
        let needsScheduling = !scheduled
        scheduled = true
        lock.unlock()
        if needsScheduling { execute { [self] in drainOne() } }
    }

    var health: JSONObject {
        lock.lock()
        defer { lock.unlock() }
        return [
            "pending_snapshots": .int(pending == nil ? 0 : 1),
            "scheduled": .bool(scheduled),
            "superseded_visuals": .int(Int64(clamping: replaced)),
            "latest_committed_revision": latest.map { .int(Int64(clamping: $0.revision)) } ?? .null,
            // Submission is recorded by BorderRenderer; this mailbox cannot
            // observe physical presentation and never manufactures its stamp.
            "visible_frame_evidence": .null,
        ]
    }

    private func drainOne() {
        lock.lock()
        let snapshot = pending
        pending = nil
        lock.unlock()
        if let snapshot { present(snapshot) }
        lock.lock()
        let needsScheduling = pending != nil
        if !needsScheduling { scheduled = false }
        lock.unlock()
        if needsScheduling { execute { [self] in drainOne() } }
    }
}
