import Foundation
import LeylineModel

private final class RecoveryFixtureOperations: @unchecked Sendable {
    private let lock = NSLock()
    private var work: [@Sendable () -> Void] = []
    func enqueue(_ operation: @escaping @Sendable () -> Void) { lock.lock(); work.append(operation); lock.unlock() }
    func runOne() { lock.lock(); let item = work.isEmpty ? nil : work.removeFirst(); lock.unlock(); item?() }
}
private final class RecoveryFixtureState: @unchecked Sendable {
    private let lock = NSLock()
    private var failure = true
    private var session: UInt64 = 3
    private var epoch: UInt64 = 7
    private var captures: [String] = []
    private var deltas: [JSONObject] = []
    var isFailing: Bool { get { lock.lock(); defer { lock.unlock() }; return failure } set { lock.lock(); failure = newValue; lock.unlock() } }
    var sessionGeneration: UInt64 { get { lock.lock(); defer { lock.unlock() }; return session } set { lock.lock(); session = newValue; lock.unlock() } }
    var observationEpoch: UInt64 { get { lock.lock(); defer { lock.unlock() }; return epoch } set { lock.lock(); epoch = newValue; lock.unlock() } }
    var count: Int { lock.lock(); defer { lock.unlock() }; return captures.count }
    var latest: JSONObject? { lock.lock(); defer { lock.unlock() }; return deltas.last }
    func capture(_ request: ProjectionSnapshotRequest) -> ProjectionWorldSnapshot {
        lock.lock(); captures.append(request.reason); let failing = failure; lock.unlock()
        return ProjectionWorldSnapshot(windowsOnscreen: 1, focus: failing ? .null : .object(["window_id": .int(11), "eligible": .bool(true)]),
            observation: ["world_complete": .bool(!failing), "failure_code": failing ? .string("ax_window_identity_read_failed:-25204") : .null,
                          "world_failure_code": failing ? .string("ax_window_identity_read_failed:-25204") : .null])
    }
    func deliver(_ delta: JSONObject) { lock.lock(); deltas.append(delta); lock.unlock() }
}
/// Actual feed + actual recovery coordinator; fake scheduling/AX capture supplies deterministic faults.
func runProjectionTransientRecoveryScenarios(test: inout SelfTest) {
    let path = SelfTestFixtures.url("feed/transient-recovery.json")
    guard let data = try? Data(contentsOf: path), let fixture = try? JSONValue.parse(data),
          let codes = fixture.at(path: "transient_codes")?.arrayValue?.compactMap(\.stringValue) else {
        test.check(false, "transient-recovery/fixture-load"); return
    }
    test.check(codes.count == 6 && codes.allSatisfy(ProjectionRecovery.isTransient)
        && !ProjectionRecovery.isTransient(fixture.requiredString("nontransient_code"))
        && fixture.at(path: "delay_milliseconds")?.intValue == Int64(ResidentUnsettledRetry.firstDelayMilliseconds),
        "transient-recovery/slow-application-faults-use-the-unsettled-wait")
    let operations = RecoveryFixtureOperations(), state = RecoveryFixtureState(), observer = FakeAccessibilityObserver()
    let feed = ProjectionInputFeed(observer: observer, captureTargeted: { state.capture($0) },
        executeOnObservationLane: { operations.enqueue($0) },
        recoverySessionGeneration: { state.sessionGeneration }, recoveryObservationEpoch: { state.observationEpoch },
        deliver: { state.deliver($0) })
    let app = ProjectionApplication(pid: 12157, name: "Fixture")
    feed.start(frontmost: app)
    let generation = feed.currentGeneration
    for _ in 0..<5 { feed.unsettledRecovery(frontmost: app) }
    test.check(state.latest?["recovery_pending"] == .bool(true) && state.latest?["recovery_reason"] == .string(codes[2])
        && feed.currentGeneration == generation && observer.attaches.count == 1 && state.count == 6,
        "transient-recovery/repeated-failures-keep-one-cause-without-replacing-a-healthy-registration")
    state.isFailing = false
    observer.emitHealth(.degraded(pid: app.pid, generation: generation, reason: codes[1]))
    operations.runOne()
    test.check(state.latest?["focus"] == .null && state.latest?["recovery_pending"] == .bool(true),
        "transient-recovery/degraded-registration-blocks-stale-focus")
    feed.unsettledRecovery(frontmost: app)
    test.check(observer.attaches.count == 2 && state.latest?["event"] == .string("explicit_recovery")
        && state.latest?["recovery_pending"] == .bool(false) && state.latest?["capture_epoch"] == .int(7),
        "transient-recovery/fresh-baseline-repairs-degraded-registration")
    feed.wake(frontmost: app)
    let pending = state.latest?["recovery_reason"] == .string("desktop_settling")
    feed.unsettledRecovery(frontmost: app)
    test.check(pending && state.latest?["recovery_pending"] == .bool(false),
        "settle/wake-requires-a-second-agreeing-sample")
    var recovery = ProjectionRecovery()
    let health = AccessibilityObserverHealth(ready: true, pid: 1, generation: 1, windowNotificationsReady: true, degradedReason: nil)
    func sample(_ id: Int64) -> ProjectionWorldSnapshot {
        .init(windowsOnscreen: 1, focus: .null, observation: ["world_complete": .bool(true)],
              windows: [.object(["window_id": .int(id)])])
    }
    let observations = [("space_changed", 1), ("explicit_recovery", 2), ("explicit_recovery", 2)].map {
        recovery.observe(event: $0.0, snapshot: sample(Int64($0.1)), health: health)
    }
    test.check(observations == ["desktop_settling", "desktop_settling", nil],
        "settle/keep-reading-until-successive-membership-agrees")
    feed.visibilityChanged(frontmost: app)
    test.check(state.latest?["event"] == .string("application_visibility_changed")
        && WorldEvent.sweep.contains("application_visibility_changed") && WorldEvent.reconcileTriggers.contains("application_visibility_changed"),
        "feed/hide-and-unhide-refresh-membership")
    let interrupted = ProjectionInputFeed(observer: FakeAccessibilityObserver(), captureTargeted: { request in
        state.observationEpoch += 1
        return state.capture(request)
    }, executeOnObservationLane: { operations.enqueue($0) }, recoveryObservationEpoch: { state.observationEpoch },
        deliver: { _ in state.sessionGeneration += 1 })
    interrupted.start(frontmost: app)
    test.check(state.sessionGeneration == 3, "feed/an-epoch-retired-mid-read-cannot-publish")
    let check = WindowMembershipCheck { operations.enqueue($0) }
    for _ in 0..<10 { check.activity { state.sessionGeneration += 1 } }
    operations.runOne(); operations.runOne()
    check.activity { state.sessionGeneration += 1 }
    check.cancel(); operations.runOne()
    test.check(state.sessionGeneration == 4, "membership/activity-coalesces-and-stop-retires-queued-check")
    let member: JSONValue = .object(["app": .string("Player"), "window_id": .int(11), "eligible": .bool(true),
        "resizable": .bool(true), "role": .string("AXWindow"), "subrole": .string("AXStandardWindow")])
    var world: JSONObject = ["focus": member, "windows": .array([member])]
    let model: JSONValue = .object(["fixed_aspect_apps": .array([.string("Player")])])
    ResidentWindowEligibility(model)?.apply(to: &world)
    test.check(world["focus"]?.at(path: "eligible") == .bool(false)
        && world["windows"]?.arrayValue?.first?.at(path: "eligible") == .bool(false)
        && ResidentPlanner.eligibleWindows([member], state: model) == [],
        "membership/learned-shape-is-shared-by-focus-observation-and-planning")
    testRecoveryLog(test: &test)
}

private func testRecoveryLog(test: inout SelfTest) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let log = ResidentRecoveryLog(root: root)
    func snapshot(_ revision: UInt64, _ status: String, extra: JSONObject = [:]) -> CoreCommittedSnapshot {
        .init(revision: revision, world: .object(extra.merging(["resident_status": .string(status),
            "resident_unavailable_reason": .string("ax_untrusted"), "secret": .string("forbidden")])), receiptUptimeNs: 1)
    }
    let start = snapshot(1, "Starting")
    log.observe(start, retry: .null, now: 1)
    log.observe(start, retry: .null, now: 5_000_000_002)
    log.observe(start, retry: .null, now: 6_000_000_002)
    log.observe(snapshot(2, "Recovery needed"), retry: .null)
    log.flush()
    let next = ResidentRecoveryLog(root: root)
    next.observe(snapshot(3, "Running", extra: ["event": .string("action_result"),
        "last_result": .object(["action_id": .string("world.reconcile"), "status": .string("failed")])]), retry: .null)
    next.flush()
    let path = ResidentLayout.state(root: root) + "/recovery"
    let files = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    let entries = files.compactMap { try? JSONValue.parse(Data(contentsOf: URL(fileURLWithPath: path + "/" + $0))) }
    test.check(entries.count == 3 && entries.allSatisfy { !$0.canonical().contains("forbidden") }
        && ["recovery_needed", "unverified_pass", "wait_over_five_seconds"].allSatisfy { key in
            entries.contains { $0.at(path: key) == .bool(true) }
        }, "recovery/records-survive-relaunch-without-raw-world-data")
}

/// Boundary scenarios verify the whole-message reserve independently of AX IO.
func runProjectionAXReadBudgetScenarios(test: inout SelfTest) {
    let path = SelfTestFixtures.url("feed/ax-read-budget.json")
    guard let data = try? Data(contentsOf: path), let fixture = try? JSONValue.parse(data),
          let scenarios = fixture.at(path: "scenarios")?.arrayValue, scenarios.count == 5 else {
        test.check(false, "ax-read-budget/nonempty-fixture-load"); return
    }
    for row in scenarios {
        let started = row.requiredUInt64("started"), now = row.requiredUInt64("now")
        let allowed = projectionAXReadBudgetAllowsCall(started: started, now: now)
        test.check(allowed == row.at(path: "allowed")!.boolValue!
            && (!allowed || now - started + TargetedProjectionSnapshot.axMessageBudgetNs <= TargetedProjectionSnapshot.axTotalReadBudgetNs),
            "ax-read-budget/" + row.requiredString("name"))
    }
}
