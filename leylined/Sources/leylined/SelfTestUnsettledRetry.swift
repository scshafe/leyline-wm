import Foundation
import LeylineModel

/// Deadlines the test delivers by hand. Shared with the controller-rig loop scenario.
final class UnsettledRetryFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var timers: [(delay: UInt64, cancelled: Bool, delivered: Bool, operation: @Sendable () -> Void)] = []
    private var attempts: [(cause: String, attempt: Int)] = []
    private var holding = false
    private var deferring = false
    private var completions: [@Sendable (Bool) -> Void] = []
    var holds: Bool { get { lock.withLock { holding } } set { lock.withLock { holding = newValue } } }
    /// While true an attempt does not report back until `finishRead` is called, like
    /// a read still running on the observation lane.
    var defers: Bool { get { lock.withLock { deferring } } set { lock.withLock { deferring = newValue } } }
    func finishRead(_ read: Bool = true) {
        let completion = lock.withLock { completions.isEmpty ? nil : completions.removeFirst() }
        completion?(read)
    }
    var delays: [UInt64] { lock.withLock { timers.map(\.delay) } }
    var live: Int { lock.withLock { timers.filter { !$0.cancelled && !$0.delivered }.count } }
    var seen: [String] { lock.withLock { attempts.map { "\($0.cause)#\($0.attempt)" } } }
    func schedule(_ delay: UInt64, _ operation: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        lock.lock(); timers.append((delay, false, false, operation)); let index = timers.count - 1; lock.unlock()
        return { [self] in lock.withLock { timers[index].cancelled = true } }
    }
    func attempt(_ cause: String, _ attempt: Int, _ finished: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        attempts.append((cause, attempt))
        let read = !holding, parked = deferring
        if parked { completions.append(finished) }
        lock.unlock()
        if !parked { finished(read) }
    }
    /// Deliver the newest timer whether or not it was cancelled: a cancelled deadline
    /// that was already queued must be rejected by its ticket, not by luck.
    func fireLatest() { fire(lock.withLock { timers.count } - 1) }
    func fire(_ index: Int) {
        let operation = lock.withLock { () -> (@Sendable () -> Void)? in
            guard timers.indices.contains(index) else { return nil }
            timers[index].delivered = true
            return timers[index].operation
        }
        operation?()
    }
}

/// The unsettled retry and the rules that arm it. No AppKit, AX, sockets or real timers.
func runResidentUnsettledRetryScenarios(test: inout SelfTest) {
    typealias Retry = ResidentUnsettledRetry
    test.check((0..<9).map { Retry.delayMilliseconds(attempt: $0) } == [100, 200, 400, 800, 1_600, 3_200, 5_000, 5_000, 5_000]
        && Retry.delayMilliseconds(attempt: 10_000) == 5_000 && Retry.delayMilliseconds(attempt: -1) == 100,
        "unsettled-retry/waits-start-at-100ms-and-double-to-a-five-second-cap")
    test.check((0..<12).map { Retry.delayMilliseconds(attempt: $0, urgent: false) }
            == [100, 200, 400, 800, 1_600, 3_200, 6_400, 12_800, 25_600, 51_200, 60_000, 60_000]
        && Retry.delayMilliseconds(attempt: 10_000, urgent: false) == 60_000,
        "unsettled-retry/a-layout-owed-on-a-readable-running-desktop-backs-off-to-a-sixty-second-cap")

    let fixture = UnsettledRetryFixture()
    let retry = Retry(schedule: { fixture.schedule($0, $1) }, attempt: { fixture.attempt($0, $1, $2) })
    retry.update(cause: nil, externalEvent: true)
    test.check(fixture.delays.isEmpty && retry.snapshot.at(path: "pending") == .bool(false)
        && retry.snapshot.at(path: "next_delay_milliseconds") == .null,
        "unsettled-retry/a-settled-desktop-holds-no-timer")
    retry.update(cause: "evidence_timeout", externalEvent: false)
    retry.update(cause: "evidence_timeout", externalEvent: false)
    test.check(fixture.delays == [100] && fixture.live == 1 && retry.snapshot.at(path: "pending") == .bool(true),
        "unsettled-retry/a-reported-cause-arms-one-timer-however-often-it-is-reported")
    for _ in 0..<40 { fixture.fireLatest() }
    test.check(fixture.delays.prefix(8) == [100, 200, 400, 800, 1_600, 3_200, 5_000, 5_000]
        && fixture.delays.count == 41 && fixture.delays.suffix(30).allSatisfy { $0 == 5_000 }
        && fixture.seen.count == 40 && fixture.seen.first == "evidence_timeout#0"
        && retry.snapshot.at(path: "read_count")?.intValue == 40 && retry.snapshot.at(path: "pending") == .bool(true),
        "unsettled-retry/forty-failed-attempts-later-it-is-still-retrying-every-five-seconds")
    let beforeEvent = fixture.delays.count
    retry.update(cause: "evidence_timeout", externalEvent: true)
    test.check(fixture.delays.count == beforeEvent + 1 && fixture.delays.last == 100 && fixture.live == 1,
        "unsettled-retry/a-genuine-event-restarts-the-wait-from-100ms")
    let attemptsBeforeStale = fixture.seen.count
    fixture.fire(beforeEvent - 1)
    test.check(fixture.seen.count == attemptsBeforeStale && fixture.delays.count == beforeEvent + 1,
        "unsettled-retry/a-cancelled-deadline-that-still-fires-reads-nothing")
    retry.update(cause: "display_usable_frame_unknown:display=EXTERNAL", externalEvent: false)
    fixture.fireLatest()
    test.check(fixture.seen.last == "display_usable_frame_unknown:display=EXTERNAL#0" && fixture.delays.last == 200,
        "unsettled-retry/an-attempt-is-given-the-cause-current-when-it-fires")
    fixture.holds = true
    let readsBeforeHold = retry.snapshot.at(path: "read_count")?.intValue
    fixture.fireLatest(); fixture.fireLatest()
    test.check(retry.snapshot.at(path: "read_count")?.intValue == readsBeforeHold
        && retry.snapshot.at(path: "hold_count")?.intValue == 2 && fixture.delays.suffix(2) == [400, 800] && fixture.live == 1,
        "unsettled-retry/a-held-attempt-reads-nothing-backs-off-and-stays-armed")
    fixture.holds = false
    let beforeSettle = fixture.delays.count, attemptsBeforeSettle = fixture.seen.count
    retry.update(cause: nil, externalEvent: false)
    fixture.fireLatest()
    test.check(fixture.live == 0 && fixture.delays.count == beforeSettle && fixture.seen.count == attemptsBeforeSettle
        && retry.snapshot.at(path: "cause") == .null && retry.snapshot.at(path: "attempt")?.intValue == 0,
        "unsettled-retry/settling-cancels-the-timer-and-resets-the-wait")
    retry.update(cause: "world_incomplete", externalEvent: false)
    test.check(fixture.delays.last == 100 && fixture.live == 1, "unsettled-retry/a-new-cause-after-settling-starts-again-at-100ms")

    // One read at a time. A read still running on the observation lane must finish
    // before the next wait begins, or the second read cancels the layout pass the
    // first one started.
    let flight = UnsettledRetryFixture()
    let single = Retry(schedule: { flight.schedule($0, $1) }, attempt: { flight.attempt($0, $1, $2) })
    flight.defers = true
    single.update(cause: "targeted_evidence_timeout", externalEvent: false)
    flight.fireLatest()
    single.update(cause: "targeted_evidence_timeout", externalEvent: false)
    flight.fireLatest()
    let oneInFlight = flight.seen.count == 1 && flight.delays == [100] && flight.live == 0
        && single.snapshot.at(path: "reading") == .bool(true) && single.snapshot.at(path: "pending") == .bool(false)
    flight.finishRead()
    test.check(oneInFlight && flight.delays == [100, 200] && flight.live == 1 && single.snapshot.at(path: "reading") == .bool(false),
        "unsettled-retry/the-next-wait-starts-only-when-the-read-in-flight-has-finished")
    flight.fireLatest()
    single.update(cause: "targeted_evidence_timeout", externalEvent: true)
    let noTimerDuringRead = flight.live == 0 && flight.seen.count == 2
    flight.finishRead()
    test.check(noTimerDuringRead && flight.delays.last == 100 && flight.live == 1,
        "unsettled-retry/a-genuine-event-during-a-read-restarts-the-wait-once-that-read-finishes")
    flight.fireLatest()
    single.update(cause: nil, externalEvent: false)
    flight.finishRead()
    single.update(cause: "targeted_evidence_timeout", externalEvent: false)
    test.check(flight.delays.last == 100 && single.snapshot.at(path: "attempt") == .int(0),
        "unsettled-retry/settled-during-a-read-starts-the-next-incident-at-100ms")
    flight.defers = false
    for _ in 0..<14 { single.update(cause: "targeted_evidence_timeout", urgent: false, externalEvent: false); flight.fireLatest() }
    let relaxed = flight.delays.last == 60_000 && single.snapshot.at(path: "urgent") == .bool(false)
        && single.snapshot.at(path: "delay_cap_milliseconds")?.intValue == 60_000
    single.update(cause: "world_visible_window_set_incomplete:id=7,pid=9", urgent: true, externalEvent: false)
    test.check(relaxed && flight.delays.last == 5_000 && flight.live == 1 && single.snapshot.at(path: "urgent") == .bool(true),
        "unsettled-retry/a-cause-that-becomes-urgent-shortens-a-sixty-second-wait-already-pending")

    // The level the timer follows.
    func world(_ changes: JSONObject = [:], complete: Bool? = true) -> JSONValue {
        var object: JSONObject = ["management_enabled": .bool(true), "desired_running": .bool(true),
            "resident_status": .string("Running"), "resident_starting": .bool(false),
            "observation": complete.map { .object(["world_complete": .bool($0),
                "world_failure_code": $0 ? .null : .string("world_visible_window_set_incomplete:id=7,pid=9")]) } ?? .object([:]),
            "topology": .array([.object(["display_id": .string("BUILT-IN"), "usable_frame_known": .bool(true)])])]
        for (key, value) in changes { object[key] = value }
        return .object(object)
    }
    func cause(_ world: JSONValue, trusted: Bool = true) -> String? { CoreRuntimeServices.unsettledCause(world, trusted: trusted) }
    let mark: JSONValue = .object(["reason": .string("evidence_timeout"), "request_id": .string("r")])
    test.check(cause(world()) == nil && cause(world(["layout_unsettled": .null])) == nil,
        "unsettled-cause/a-running-resident-with-a-complete-world-and-no-mark-owes-nothing")
    test.check(cause(world(["layout_unsettled": mark])) == "evidence_timeout"
        && cause(world(complete: false)) == "world_visible_window_set_incomplete:id=7,pid=9"
        && cause(world(["topology": .array([.object(["display_id": .string("EXTERNAL"), "usable_frame_known": .bool(false)])])]))
            == "display_usable_frame_unknown:display=EXTERNAL"
        && cause(world(["resident_starting": .bool(true), "resident_status": .string("Starting")])) == "resident_starting"
        && cause(world(["resident_starting": .bool(true), "resident_unavailable_reason": .string("invalidated_app_activated")]))
            == "invalidated_app_activated",
        "unsettled-cause/a-failed-layout-pass-an-incomplete-world-and-a-waiting-start-are-each-owed")
    test.check(cause(world(["layout_unsettled": mark]), trusted: false) == nil
        && cause(world(["layout_unsettled": mark, "management_enabled": .bool(false)])) == nil
        && cause(world(["layout_unsettled": mark, "desired_running": .bool(false)])) == nil
        && cause(world(["layout_unsettled": mark, "persistence_available": .bool(false)])) == nil
        && cause(world(["layout_unsettled": mark, "geometry_available": .bool(false)])) == nil
        && cause(world(["layout_unsettled": mark, "resident_status": .string("Desktop locked")])) == nil
        && cause(world(["observation": .object(["world_complete": .bool(false), "failure_code": .string("session_locked")])])) == nil
        && cause(.object(CoreStartupBootstrap.pendingDelta.merging(["management_enabled": .bool(true)]))) == nil
        && cause(world(["resident_starting": .bool(true)], complete: nil)) == nil,
        "unsettled-cause/nothing-is-retried-when-off-untrusted-locked-operator-blocked-or-not-yet-observed")

    test.check(!CoreRuntimeServices.unsettledIsUrgent(world(["layout_unsettled": mark]))
        && CoreRuntimeServices.unsettledIsUrgent(world(["resident_starting": .bool(true)]))
        && CoreRuntimeServices.unsettledIsUrgent(world(complete: false))
        && CoreRuntimeServices.unsettledIsUrgent(world(["topology": .array([.object(["display_id": .string("EXTERNAL"),
            "usable_frame_known": .bool(false)])])])),
        "unsettled-cause/a-waiting-start-and-an-unreadable-desktop-are-urgent-and-an-owed-layout-pass-is-not")
    func hold(_ world: JSONValue, effects: JSONObject = [:], reconciling: Bool = false) -> String? {
        CoreRuntimeServices.unsettledRetryHold(world, effects: .object(effects), startupReconciling: reconciling)
    }
    test.check(hold(world()) == nil && hold(world(), effects: ["in_flight": .null, "pending_count": .int(0),
            "controller_nonterminal_request_ids": .array([])]) == nil
        && hold(world(), reconciling: true) == "startup_reconcile_in_flight"
        && hold(world(["mode": .string("resize")])) == "interaction_in_progress"
        && hold(world(), effects: ["in_flight": .string("r")]) == "effect_in_flight"
        && hold(world(), effects: ["pending_count": .int(1)]) == "effect_pending"
        && hold(world(), effects: ["controller_nonterminal_request_ids": .array([.string("r")])]) == "command_queued"
        && hold(world(), effects: ["reconciliation_pending": .bool(true)]) == "layout_pass_pending"
        && CoreRuntimeServices.unsettledRetryHold(world(), effects: .object([:]), startupReconciling: false,
            startPending: true) == "lifecycle_start_in_progress",
        "unsettled-retry/it-holds-while-a-layout-pass-an-interaction-or-another-recovery-is-in-progress")

    typealias Controller = ResidentActionController
    test.check(Controller.layoutUnsettledReason(status: .accepted, reason: nil) == nil
        && Controller.layoutUnsettledReason(status: .noop, reason: "layout_unchanged") == nil
        && Controller.layoutUnsettledReason(status: .failed, reason: "minimum_constraint") == nil
        && Controller.layoutUnsettledReason(status: .failed, reason: "fixed_aspect_constraint") == nil
        && Controller.layoutUnsettledReason(status: .failed, reason: "evidence_timeout") == "evidence_timeout"
        && Controller.layoutUnsettledReason(status: .refused, reason: "queued_command_invalidated") == "queued_command_invalidated"
        && Controller.layoutUnsettledReason(status: .refused, reason: "a_reason_nobody_listed") == "a_reason_nobody_listed"
        && Controller.layoutUnsettledReason(status: .failed, reason: nil) == "layout_pass_failed",
        "layout-unsettled/any-unverified-pass-is-owed-whatever-its-reason-and-a-size-constraint-is-not")

    test.check(WorldEvent.external.isSuperset(of: ["world_seed", "wake_recovery", "topology_changed", "space_changed",
            "app_activated", "app_terminated", "trust_changed"])
        && WorldEvent.external.contains("window_set_aside") && WorldEvent.reconcileTriggers.contains("window_set_aside")
        && !WorldEvent.sweep.contains("window_set_aside") && !WorldEvent.hardInvalidating.contains("window_set_aside")
        && !WorldEvent.external.contains("explicit_recovery") && !WorldEvent.external.contains("action_result")
        && !WorldEvent.external.contains("resident_start_waiting") && WorldEvent.sweep.contains("explicit_recovery")
        && WorldEvent.reconcileTriggers.contains("explicit_recovery") && !WorldEvent.hardInvalidating.contains("explicit_recovery"),
        "unsettled-retry/its-own-read-is-a-full-baseline-that-plans-a-layout-pass-without-restarting-its-wait")

    // What ends a start, and what only makes it wait.
    func needsOperator(_ reason: String, _ changes: JSONObject = [:]) -> Bool {
        CoreRuntimeServices.startupNeedsOperator(reason: reason, world: world(changes))
    }
    test.check(needsOperator("resident_input_unavailable") && needsOperator("journal_append_failed")
        && needsOperator("minimum_store_invalid") && needsOperator("fixed_aspect_store_invalid")
        && needsOperator("planning_or_persistence_unavailable", ["persistence_available": .bool(false)])
        && needsOperator("planning_or_persistence_unavailable", ["geometry_available": .bool(false)]),
        "startup-wait/only-saved-state-settings-or-the-input-tap-end-a-start")
    test.check(["world_incomplete", "queued_command_invalidated", "invalidated_app_activated", "space_identity_unavailable",
            "space_contexts_unavailable", "window_space_membership_or_identity_invalid", "evidence_timeout", "ax_untrusted",
            "startup_reconcile_stale", "startup_reconciliation_scope_changed", "world_reconcile_failed",
            "a_reason_nobody_listed"].allSatisfy { !needsOperator($0) },
        "startup-wait/every-other-failed-start-waits-including-reasons-nobody-listed")

    let gate = ResidentStartupSeedGate()
    let first = gate.rearm(generation: 4, observationEpoch: 2)
    let reconcilingAtStart = gate.isReconciling
    let waiting = gate.waitForRecovery(first, generation: 4, observationEpoch: 2)
    let idleWhileWaiting = !gate.isReconciling && gate.blocksClaims
    let finishedEarly = gate.rearm(generation: 4, observationEpoch: 2)
    _ = gate.finish(finishedEarly, generation: 4, observationEpoch: 2)
    let unblocked = !gate.blocksClaims
    let resumed = gate.resumeWaiting(generation: 4, observationEpoch: 2)
    var sweep = world().objectValue ?? [:]
    sweep["event"] = .string("explicit_recovery")
    let admitted = gate.observe(CoreCommittedSnapshot(revision: 9, world: .object(sweep), receiptUptimeNs: 0),
        generation: 4, observationEpoch: 2)
    test.check(reconcilingAtStart && waiting && idleWhileWaiting && unblocked && admitted == resumed
        && gate.isReconciling && gate.blocksClaims,
        "startup-wait/a-waiting-start-reconciles-again-on-the-retrys-own-read-and-blocks-claims-meanwhile")
}
