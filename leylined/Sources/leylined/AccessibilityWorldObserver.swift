// @canonical accessibility_world_observation -- all background app/window
// lifecycle registrations reuse AccessibilityFocusObserver on dedicated loops.
// Related: TargetedProjectionSnapshot. No second notification implementation.
import ApplicationServices
import Foundation

protocol ProjectionWorldObserving: AnyObject, Sendable {
    var onEvent: (@Sendable (AccessibilityFocusEvent) -> Void)? { get set }
    var unavailableOwners: [pid_t: String] { get }
    func retryOwners(generation: UInt64) -> Result<Void, ProjectionObservationFailure>
    func begin(ownerPids: Set<pid_t>, generation: UInt64) -> Result<Void, ProjectionObservationFailure>
    func replace(inventory: ProjectionWindowInventory, generation: UInt64) -> Result<Void, ProjectionObservationFailure>
    func stop(generation: UInt64)
}

extension ProjectionWorldObserving {
    var unavailableOwners: [pid_t: String] { [:] }
    func retryOwners(generation: UInt64) -> Result<Void, ProjectionObservationFailure> { .success(()) }
}

final class AccessibilityWorldObserver: ProjectionWorldObserving, @unchecked Sendable {
    private let trustedProvider: @Sendable () -> Bool
    private var observers: [pid_t: AccessibilityFocusObserver] = [:]
    private(set) var unavailableOwners: [pid_t: String] = [:]
    private var generation: UInt64 = 0
    var onEvent: (@Sendable (AccessibilityFocusEvent) -> Void)?

    init(trustedProvider: @escaping @Sendable () -> Bool) { self.trustedProvider = trustedProvider }

    /// No window is authoritative without a concrete lifecycle source. One
    /// owner's failed enrollment quarantines that owner until a full sweep
    /// first establishes fresh coverage, then reads its inventory again.
    func begin(ownerPids: Set<pid_t>, generation: UInt64)
        -> Result<Void, ProjectionObservationFailure> {
        stop(generation: generation)
        self.generation = generation
        return enroll(ownerPids, generation: generation)
    }

    func retryOwners(generation: UInt64) -> Result<Void, ProjectionObservationFailure> {
        guard self.generation == generation else { return .failure(.init(code: "ax_world_registration_generation_mismatch")) }
        return enroll(Set(unavailableOwners.keys), generation: generation)
    }

    private func enroll(_ ownerPids: Set<pid_t>, generation: UInt64) -> Result<Void, ProjectionObservationFailure> {
        for pid in ownerPids.sorted() {
            let observer = AccessibilityFocusObserver(trustedProvider: trustedProvider)
            observer.onEvent = { [weak self] in self?.onEvent?($0) }
            observer.onHealthChanged = { [weak self] health in
                guard !health.ready else { return }
                self?.onEvent?(AccessibilityFocusEvent(
                    kind: .worldObserverDegraded, pid: pid, generation: generation,
                    isWorldObservation: true, degradedReason: health.degradedReason))
            }
            let health = observer.attachWorld(to: pid, generation: generation, windows: [])
            guard health.ready else {
                observer.detach(generation: generation)
                guard trustedProvider() else { return .failure(.init(code: "ax_untrusted")) }
                unavailableOwners[pid] = health.degradedReason ?? "ax_world_observer_registration_failed"
                continue
            }
            unavailableOwners.removeValue(forKey: pid)
            observers[pid] = observer
        }
        return .success(())
    }

    func replace(inventory: ProjectionWindowInventory, generation: UInt64)
        -> Result<Void, ProjectionObservationFailure> {
        if self.generation != generation || Set(observers.keys).union(unavailableOwners.keys) != inventory.ownerPids {
            if case .failure(let failure) = begin(ownerPids: inventory.ownerPids, generation: generation) {
                return .failure(failure)
            }
        }
        let grouped = Dictionary(grouping: inventory.handles, by: \.pid)
        for pid in inventory.ownerPids.sorted() where unavailableOwners[pid] == nil {
            guard let observer = observers[pid] else {
                return .failure(.init(code: "ax_world_owner_observer_missing"))
            }
            let health = observer.registerWorldWindows(grouped[pid] ?? [], generation: generation)
            guard health.ready else {
                guard trustedProvider() else { return .failure(.init(code: "ax_untrusted")) }
                observer.detach(generation: generation)
                observers.removeValue(forKey: pid)
                unavailableOwners[pid] = health.degradedReason ?? "ax_world_registration_failed"
                continue
            }
        }
        return .success(())
    }

    func stop(generation: UInt64) {
        for observer in observers.values { observer.detach(generation: generation) }
        observers.removeAll()
        unavailableOwners.removeAll()
    }
}
