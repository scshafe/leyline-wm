// Drive the actual lifecycle, input stop barrier, observer feed, controller,
// journal, seed gate and retry. No desktop, tap, user settings or AX writes.
import Foundation
import LeylineModel

private final class LifecycleNoEffects: ResidentEffectorPort, Sendable {
    let writes = Recorded<String>()
    func issue(request: ResidentEffectRequest, frame: Frame, completion: @escaping @Sendable (String?) -> Void) {
        writes.append(request.requestID)
        completion("fixture_no_live_effects")
    }
    func cancel(requestID: String) {}
}

func runLifecycleRecoveryChecks(home: String, test: inout SelfTest) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ley-life-" + UUID().uuidString)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        guard let world = SelfTestFixtures.json("resident_commands/two_spaces.json", root: home)?.at(path: "world"),
              let topology = world.at(path: "topology")?.arrayValue,
              let spaces = world.at(path: "space_contexts")?.arrayValue else {
            test.check(false, "lifecycle/fixture-required"); return
        }
        let queue = DispatchQueue(label: "lifecycle.test.capture")
        let server = CoreServer(socketPath: selfTestSocketPath("lifecycle-unused"))
        let port = LifecycleNoEffects()
        let trusted = ResidentAtomic(true), listen = ResidentAtomic(true)
        let journal = ResidentEffectorFileJournal(path: directory.appendingPathComponent("journal.jsonl").path)
        let captures = Recorded<String>(), taps = Recorded<Bool>(), transitions = Recorded<JSONValue>()
        let snapshots = TargetedProjectionSnapshot(trustedProvider: { false })
        let feed = ProjectionInputFeed(observer: FakeAccessibilityObserver(), captureTargeted: { request in
            captures.append(request.reason)
            let readable = captures.count > 1
            return ProjectionWorldSnapshot(windowsOnscreen: 0, focus: .null, observation: [
                "world_complete": .bool(readable), "ready": .bool(readable),
                "world_failure_code": readable ? .null : .string("world_lifecycle_observer_unavailable")],
                windows: [], topology: topology, activeContext: spaces[0], spaceContexts: spaces)
        }, executeOnObservationLane: { queue.async(execute: $0) }, deliver: { delta in
            _ = server.applyWorldDelta(delta)
        })
        let controller = ResidentActionController(server: server, snapshots: snapshots, observationQueue: queue,
            journal: journal, gap: 0, effectPort: port)
        let services = try CoreRuntimeServices(server: server, home: home, observationQueue: queue, feed: feed,
            snapshots: snapshots, renderer: nil, actions: controller, journal: journal,
            trustedProvider: { trusted.load(ordering: .acquiring) },
            environment: ResidentLifecycleEnvironment(installDesktopServices: false, settings: {
                ResidentSettingsSnapshot(spacesEnabled: [:], desiredRunning: true, present: true, errorCode: nil, generation: 1)
            }, frontmost: { ProjectionApplication(pid: 500, name: "Fixture") }, startTap: { _ in
                let granted = listen.load(ordering: .acquiring); taps.append(granted); return granted
            }, mayListen: { listen.load(ordering: .acquiring) }), usableDisplayFrames: { [:] })
        server.setCommittedSnapshotHandler { [weak services] snapshot in
            transitions.append(snapshot.world)
            services?.receive(snapshot)
        }
        defer { server.setCommittedSnapshotHandler(nil); services.stopForShutdown() }
        func wait(_ predicate: () -> Bool) -> Bool {
            let end = Date(timeIntervalSinceNow: 3)
            while Date() < end {
                if predicate() { return true }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
            }
            return predicate()
        }
        func running() -> Bool {
            let world = server.worldState
            return world.at(path: "resident_status") == .string("Running")
                && world.at(path: "resident_running") == .bool(true)
                && world.at(path: "startup_readiness.readiness_verified") == .bool(true)
        }
        services.lifecycleForTest(.start)
        let settled = wait { running() && services.retrySnapshot.at(path: "pending") == .bool(false) }
        test.check(settled && transitions.values.contains { $0.worldEvent == "resident_start_waiting"
            && $0.at(path: "resident_status") == .string("Starting") }
            && captures.values.starts(with: ["world_seed", "explicit_recovery"]) && taps.values == [true],
            "lifecycle/a-real-start-waits-retries-and-claims-only-on-a-verified-layout")

        // Queue a tap admission and invalidate its read before the queued
        // lifecycle recheck. The next complete observation must start it.
        let count = taps.count
        services.simulateUnlatchedTapForTest {
            _ = server.applyWorldDelta(["event": .string("fixture_admitted")])
            _ = server.applyWorldDelta(["event": .string("fixture_interrupted"),
                "observation": .object(["world_complete": .bool(false)])])
        }
        let held = taps.count == count
        _ = server.applyWorldDelta(["event": .string("fixture_restored"),
            "observation": .object(["world_complete": .bool(true)])])
        test.check(held && wait { taps.count == count + 1 },
            "lifecycle/an-interrupted-lifecycle-recheck-does-not-latch-tap-start")

        trusted.store(false, ordering: .releasing)
        services.auditRecovery()
        let parked = wait { server.worldState.at(path: "resident_unavailable_reason") == .string("ax_untrusted") }
        services.sessionUnavailable()
        test.check(parked && server.worldState.at(path: "resident_status") == .string("Recovery needed"),
            "lifecycle/lock-does-not-hide-missing-accessibility")
        listen.store(false, ordering: .releasing); trusted.store(true, ordering: .releasing)
        services.auditRecovery()
        let inputBlocked = wait { server.worldState.at(path: "resident_unavailable_reason") == .string("resident_input_unavailable") }
        listen.store(true, ordering: .releasing)
        services.auditRecovery()
        test.check(inputBlocked && wait(running) && taps.values.suffix(2) == [false, true],
            "lifecycle/cleared-accessibility-and-input-grants-resume-the-resident")

        // A real checkpoint with a high-water above the resident's running
        // revision must be installed before any new journal writer is admitted.
        let checkpoint: JSONValue = .object(["test_saved_layout": .bool(true)])
        for kind in ["model_state_intent", "model_state_commit"] {
            try journal.append(.object(["type": .string(kind), "request_id": .string("restore"),
                "revision": .int(900), "state": checkpoint]))
        }
        _ = server.applyWorldDelta(["event": .string("persistence_failed"),
            "persistence_available": .bool(false), "journal_highwater_available": .bool(false)])
        services.auditRecovery()
        test.check(wait { server.currentRevision > 900 && running() }
            && transitions.values.contains { $0.worldEvent == "journal_recovered"
                && $0.at(path: "model_state.test_saved_layout") == .bool(true) },
            "lifecycle/cleared-journal-fault-restores-checkpoint-and-revision-before-resume")
        services.lifecycleForTest(.stop)
        let stopped = wait { server.worldState.at(path: "resident_status") == .string("Stopped") }
        services.auditRecovery()
        services.simulateUnlatchedTapForTest {}
        test.check(stopped && !server.worldState.managementEnabled && port.writes.count == 0,
            "lifecycle/permission-audit-never-resumes-an-operator-stop-or-issues-a-frame")
    } catch { test.check(false, "lifecycle/fixture-error-\(error)") }
}
