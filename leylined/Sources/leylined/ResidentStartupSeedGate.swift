import Foundation
import LeylineModel

/// @canonical resident_startup_seed_gate -- one event-driven native startup.
/// Pending or partial capture is not a failed reconciliation. Claims remain
/// blocked until a real baseline and the owner's reconciliation both complete.
final class ResidentStartupSeedGate: @unchecked Sendable {
    struct Scope: Equatable, Sendable {
        let generation: UInt64
        let observationEpoch: UInt64
    }
    private let lock = NSLock()
    private var awaiting = true
    private var scope: Scope?
    private var reconciling = false

    var blocksClaims: Bool { lock.withLock { awaiting } }
    /// A startup reconciliation is in flight. The unsettled retry holds meanwhile:
    /// a fresh read would cancel the frames that reconciliation is still placing.
    var isReconciling: Bool { lock.withLock { awaiting && reconciling } }

    func arm(generation: UInt64, observationEpoch: UInt64) -> Scope? {
        lock.withLock {
            guard awaiting, scope == nil else { return nil }
            let token = Scope(generation: generation, observationEpoch: observationEpoch)
            scope = token
            return token
        }
    }

    /// A lifecycle Start, Restart or reset begins its own baseline reconciliation
    /// directly, with whatever world the feed has. It re-arms the same wait with
    /// that reconciliation already in flight, so an incomplete world keeps the
    /// resident Starting and observing instead of parking it. Any earlier token is
    /// retired; the caller has already cancelled the lifecycle that owned it.
    func rearm(generation: UInt64, observationEpoch: UInt64) -> Scope {
        lock.withLock {
            let token = Scope(generation: generation, observationEpoch: observationEpoch)
            awaiting = true; scope = token; reconciling = true
            return token
        }
    }

    func isCurrent(_ token: Scope, generation: UInt64, observationEpoch: UInt64) -> Bool {
        lock.withLock { awaiting && scope == token && token.generation == generation && token.observationEpoch == observationEpoch }
    }

    func observe(_ snapshot: CoreCommittedSnapshot, generation: UInt64, observationEpoch: UInt64) -> Scope? {
        lock.withLock {
            guard awaiting, !reconciling, let token = scope,
                  token.generation == generation, token.observationEpoch == observationEpoch,
                  snapshot.world.managementEnabled,
                  snapshot.world.worldComplete == true else { return nil }
            let event = snapshot.world.worldEvent
            let baseline = WorldEvent.sweep.contains(event)
                || (event == "app_activated" && snapshot.world.at(path: "observation.world_recovered")?.boolValue == true)
            guard baseline else { return nil }
            reconciling = true
            return token
        }
    }

    /// A real source loss while initial reconciliation runs waits for a distinct
    /// complete recovery event. The failure itself cannot schedule another try.
    func waitForRecovery(_ token: Scope, generation: UInt64, observationEpoch: UInt64) -> Bool {
        lock.withLock {
            guard awaiting, scope == token, token.generation == generation, token.observationEpoch == observationEpoch else { return false }
            reconciling = false
            return true
        }
    }

    /// A start that finished its reconciliation but could not publish Running goes
    /// back to waiting: the world moved underneath it, and the next complete
    /// baseline runs the reconciliation again.
    @discardableResult
    func resumeWaiting(generation: UInt64, observationEpoch: UInt64) -> Scope {
        lock.withLock {
            let token = Scope(generation: generation, observationEpoch: observationEpoch)
            awaiting = true; scope = token; reconciling = false
            return token
        }
    }

    @discardableResult
    func finish(_ token: Scope, generation: UInt64, observationEpoch: UInt64) -> Bool {
        lock.withLock {
            guard awaiting, reconciling, scope == token,
                  token.generation == generation, token.observationEpoch == observationEpoch else { return false }
            awaiting = false; scope = nil; reconciling = false
            return true
        }
    }

    func cancel() { lock.withLock { awaiting = false; scope = nil; reconciling = false } }
}
