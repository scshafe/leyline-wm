import Foundation
import LeylineModel

/// @canonical window_set_aside_self_test -- which window a failed layout pass is
/// blamed on, and when repeated blame gives up on it. Pure: no controller, no clock.
func runResidentWindowFaultScenarios(test: inout SelfTest) {
    typealias Faults = ResidentWindowFaults
    let target = Frame(x: 0, y: 30, w: 600, h: 770), stuck = Frame(x: 40, y: 80, w: 500, h: 400)
    let other = Frame(x: 600, y: 30, w: 600, h: 770)
    let requested = ["1": target, "2": other], pids: [String: Int64] = ["1": 501, "2": 502]
    let second: UInt64 = 1_000_000_000
    let timeout = "targeted_evidence_timeout"

    let one = Faults.blame(reason: timeout, requested: requested, landed: ["1": stuck, "2": other])
    let rounded = Faults.blame(reason: timeout, requested: requested,
        landed: ["1": Frame(x: 0.6, y: 30, w: 599.4, h: 770), "2": other])
    test.check(one == .init(attributable: true, windows: ["1"], controlled: true) && !rounded.attributable,
        "window-faults/a-timed-out-pass-blames-the-window-read-back-away-from-its-target-and-not-app-rounding")
    let everything = Faults.blame(reason: timeout, requested: requested, landed: ["1": stuck, "2": stuck])
    let alone = Faults.blame(reason: timeout, requested: ["1": target], landed: ["1": stuck])
    test.check(everything.attributable && everything.windows == ["1", "2"] && !everything.controlled
        && alone.controlled && alone.windows == ["1"],
        "window-faults/a-pass-in-which-nothing-landed-is-not-evidence-against-any-one-window")
    let unread = Faults.blame(reason: timeout, requested: requested, landed: [:])
    let partial = Faults.blame(reason: timeout, requested: requested, landed: ["2": other])
    // A frame a notification delivered before that window was written is not the
    // read after the last write: with any target unread, nobody is blamed.
    let premature = Faults.blame(reason: timeout, requested: ["1": target, "2": other, "3": other],
        landed: ["1": target, "3": stuck])
    let earlyAlone = Faults.blame(reason: timeout, requested: requested, landed: ["1": stuck])
    test.check(!unread.attributable && !partial.attributable && !premature.attributable && !earlyAlone.attributable,
        "window-faults/only-the-read-of-every-target-after-the-last-write-is-evidence")
    let refused = Faults.blame(reason: "ax_position_issue_failed:-25200:window=1", requested: requested, landed: [:])
    let foreign = Faults.blame(reason: "ax_size_issue_failed:-25204:window=9", requested: requested, landed: [:])
    let malformed = Faults.blame(reason: "ax_size_issue_failed::window=", requested: requested, landed: [:])
    test.check(refused == .init(attributable: true, windows: ["1"], controlled: true)
        && !foreign.attributable && !malformed.attributable,
        "window-faults/an-error-the-application-returned-blames-the-window-it-names")
    // A setter that got no answer says the application was slow. With nothing else
    // landed it starts no run; another window on its target, or a lone target, does.
    let silent = Faults.blame(reason: "ax_size_issue_failed:-25204:window=2", requested: requested, landed: [:])
    let silentOffTarget = Faults.blame(reason: "ax_size_issue_failed:-25204:window=2", requested: requested, landed: ["1": stuck])
    let silentBeside = Faults.blame(reason: "ax_size_issue_failed:-25204:window=2", requested: requested, landed: ["1": target])
    let silentAlone = Faults.blame(reason: "ax_position_issue_failed:-25204:window=2", requested: ["2": other], landed: [:])
    var stalled = Faults(graceNanos: 0)
    let stall = (0..<6).map {
        stalled.passFailed(reason: "ax_size_issue_failed:-25204:window=1", requested: requested, landed: [:], pids: pids, now: UInt64($0))
    }
    test.check(silent == .init(attributable: true, windows: ["2"], controlled: false) && !silentOffTarget.controlled
        && silentBeside.controlled && silentAlone.controlled
        && stall.allSatisfy(\.isEmpty) && stalled.snapshot == .object([:]),
        "window-faults/a-setter-that-timed-out-with-nothing-else-landed-sets-nothing-aside")
    var batch = Faults(graceNanos: 0)
    let firstError = "ax_size_issue_failed:-25204:window=1"
    let secondError = "ax_position_issue_failed:-25200:window=2"
    let batchFailures = ["1": firstError, "2": secondError]
    var rejected: [Faults.Fault] = []
    for n in 0..<3 {
        rejected = batch.passFailed(reason: firstError, requested: ["1": target, "2": other, "3": target],
            landed: ["3": target], pids: pids, now: UInt64(n), setterFailures: batchFailures)
    }
    test.check(rejected == [.init(windowID: 1, pid: 501, reason: firstError),
                            .init(windowID: 2, pid: 502, reason: secondError)],
        "window-faults/a-later-landing-controls-the-first-timeout-and-both-refusals-keep-their-own-reason")
    for n in 0..<3 {
        rejected = batch.passFailed(reason: firstError, requested: requested, landed: [:], pids: pids,
            now: UInt64(n), setterFailures: batchFailures)
    }
    test.check(rejected == [.init(windowID: 2, pid: 502, reason: secondError)]
        && !Faults.blame(reason: firstError, requested: requested, landed: ["1": target, "2": other]).attributable,
        "window-faults/a-neighboring-error-is-no-control-and-a-late-landing-never-counts")
    let unattributable = ["minimum_constraint", "fixed_aspect_constraint", "invalidated_space_changed", "effect_cancelled",
        "expected_revision_mismatch", "queued_command_invalidated", "world_incomplete", "session_locked",
        "window_resolver_authority_unavailable", "effect_repair_geometry_drift", "journal_append_failed",
        "effect_observation_generation_unavailable", "ax_raise_issue_failed:-25204"]
    test.check(unattributable.allSatisfy {
        !Faults.blame(reason: $0, requested: requested, landed: ["1": stuck, "2": other]).attributable
    }, "window-faults/a-race-a-fence-a-constraint-or-lost-authority-blames-no-window")

    // Three blamed passes in a row, spread over the grace, give up on the window.
    var faults = Faults(graceNanos: 5 * second)
    func failed(_ faults: inout Faults, at now: UInt64, landed: [String: Frame] = ["1": stuck, "2": other],
                requested: [String: Frame] = requested, reason: String = timeout) -> [Faults.Fault] {
        faults.passFailed(reason: reason, requested: requested, landed: landed, pids: pids, now: now)
    }
    let quick = [failed(&faults, at: 0), failed(&faults, at: second), failed(&faults, at: 2 * second), failed(&faults, at: 4 * second)]
    let given = failed(&faults, at: 5 * second)
    test.check(quick.allSatisfy(\.isEmpty) && given == [.init(windowID: 1, pid: 501, reason: timeout)]
        && faults.snapshot == .object([:]),
        "window-faults/three-strikes-inside-the-grace-keep-retrying-and-the-first-pass-after-it-gives-up")
    var slow = Faults(graceNanos: 5 * second)
    let early = [failed(&slow, at: 0), failed(&slow, at: 60 * second)]
    test.check(early.allSatisfy(\.isEmpty) && failed(&slow, at: 120 * second).count == 1,
        "window-faults/elapsed-time-alone-does-not-give-up-before-three-blamed-passes")

    // A verified pass, or a pass in which the window landed, ends its run.
    var reset = Faults(graceNanos: 0)
    _ = failed(&reset, at: 0); _ = failed(&reset, at: 1)
    reset.passVerified()
    let afterVerified = [failed(&reset, at: 2), failed(&reset, at: 3)]
    _ = failed(&reset, at: 4, landed: ["1": target, "2": stuck])
    let afterLanding = [failed(&reset, at: 5), failed(&reset, at: 6)]
    test.check(afterVerified.allSatisfy(\.isEmpty) && afterLanding.allSatisfy(\.isEmpty)
        && failed(&reset, at: 7) == [.init(windowID: 1, pid: 501, reason: timeout)],
        "window-faults/a-verified-pass-or-a-landing-ends-the-windows-run-of-strikes")
    var racing = Faults(graceNanos: 0)
    _ = failed(&racing, at: 0); _ = failed(&racing, at: 1)
    let raced = failed(&racing, at: 2, reason: "invalidated_space_changed")
    test.check(raced.isEmpty && failed(&racing, at: 3).count == 1,
        "window-faults/a-pass-that-blames-nothing-neither-adds-a-strike-nor-ends-the-run")

    // Nothing landing anywhere starts no run; a run already started continues through it.
    var desktop = Faults(graceNanos: 0)
    let none = (0..<6).map { failed(&desktop, at: UInt64($0), landed: ["1": stuck, "2": stuck]) }
    test.check(none.allSatisfy(\.isEmpty) && desktop.snapshot == .object([:]),
        "window-faults/a-desktop-on-which-no-frame-lands-sets-nothing-aside")
    var pair = Faults(graceNanos: 0)
    let three = ["1": target, "2": other, "3": other]
    let started = pair.passFailed(reason: timeout, requested: three, landed: ["1": stuck, "2": stuck, "3": other],
        pids: ["1": 501, "2": 502, "3": 503], now: 0)
    let continued = failed(&pair, at: 1, landed: ["1": stuck, "2": stuck])
    let both = failed(&pair, at: 2, landed: ["1": stuck, "2": stuck])
    test.check(started.isEmpty && continued.isEmpty && Set(both.map(\.windowID)) == [1, 2],
        "window-faults/two-refusing-windows-are-both-given-up-on-once-a-third-proved-frames-land")
    var restarted = Faults(graceNanos: 0)
    _ = failed(&restarted, at: 0); _ = failed(&restarted, at: 1)
    restarted.reset()
    test.check(restarted.snapshot == .object([:]) && failed(&restarted, at: 2).isEmpty && failed(&restarted, at: 3).isEmpty
        && failed(&restarted, at: 4).count == 1,
        "window-faults/an-operator-start-begins-every-count-again")
    var unknown = Faults(graceNanos: 0)
    let unowned = (0..<4).map { unknown.passFailed(reason: timeout, requested: ["1": target], landed: ["1": stuck], pids: [:], now: UInt64($0)) }
    test.check(unowned.allSatisfy(\.isEmpty), "window-faults/a-window-without-a-known-owner-is-never-set-aside")
}
