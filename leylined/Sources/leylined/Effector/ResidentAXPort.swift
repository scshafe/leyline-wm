import ApplicationServices
import Foundation
import LeylineModel

private final class ResidentAXLease: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var initialFrames: [String: Frame] = [:]
    private var minimumEvidence: [String: ResidentMinimumEvidence] = [:]
    var timer: DispatchSourceTimer?
    var repairTimer: DispatchSourceTimer?
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func remember(_ frames: [String: Frame]) { lock.lock(); initialFrames = frames; lock.unlock() }
    func initialFrame(_ id: String) -> Frame? { lock.lock(); defer { lock.unlock() }; return initialFrames[id] }
    func rememberMinimum(_ id: String, _ evidence: ResidentMinimumEvidence) { lock.lock(); minimumEvidence[id] = evidence; lock.unlock() }
    func minimum(_ id: String) -> ResidentMinimumEvidence? { lock.lock(); defer { lock.unlock() }; return minimumEvidence[id] }
}

/// AppKit animates frame changes for an application whose AXEnhancedUserInterface is on
/// (assistive apps turn it on), and a position write issued during that animation can be
/// dropped. One window's frame writes run with it off; it is turned back on afterwards.
struct ResidentEnhancedInterface: Sendable {
    let read: @Sendable (pid_t) -> Bool?
    let write: @Sendable (pid_t, Bool) -> Bool

    static let live = ResidentEnhancedInterface(read: { pid in
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, TargetedProjectionSnapshot.axReadTimeoutSeconds)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, "AXEnhancedUserInterface" as CFString, &value) == .success else { return nil }
        return value as? Bool
    }, write: { pid, enabled in
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, TargetedProjectionSnapshot.axReadTimeoutSeconds)
        return AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString,
                                            enabled ? kCFBooleanTrue : kCFBooleanFalse) == .success
    })

    /// True only when the attribute was on and is now off; the caller must restore it.
    func suspend(_ pid: pid_t) -> Bool { read(pid) == true && write(pid, false) }
    func restore(_ pid: pid_t) { _ = write(pid, true) }
}

/// On a display above the primary, AppKit can acknowledge a shrink but
/// keep the old height when the new bottom would fall in the last 24
/// points above Quartz y=0. Approach from below the requested height
/// only after observing that exact refusal. The next write uses the goal.
func residentShrinkBridge(before: Frame, observed: Frame, target: Frame) -> CGSize? {
    let boundary = -24.0
    let height = boundary - observed.y
    guard target.maxY <= 0, observed.y + target.h > boundary,
          observed.y + target.h <= 0, height > 0,
          before.h - target.h > ResidentEffector.unchangedTolerance,
          abs(observed.h - before.h) <= ResidentEffector.unchangedTolerance,
          abs(observed.w - target.w) <= ResidentEffector.unchangedTolerance,
          abs(observed.y - before.y) <= ResidentEffector.unchangedTolerance,
          abs(observed.x - before.x) <= ResidentEffector.unchangedTolerance else { return nil }
    return CGSize(width: observed.w, height: height)
}

enum ResidentFrameRepair {
    /// A frame that moved no more than this since the write has settled.
    static let settledTolerance = 1.0
    /// A settled frame further than this from its target is a repair candidate.
    static let repairThreshold = 2.0
}

/// A settled frame mismatch is only a repair candidate. Progress or external
/// geometry drift cannot authorize replay, and no candidate establishes a minimum.
func residentFrameRepairCandidate(initial: Frame?, current: Frame, target: Frame) -> Bool {
    guard let initial, Geometry.frameEq(initial, current, tol: ResidentFrameRepair.settledTolerance) else { return false }
    return !Geometry.frameEq(current, target, tol: ResidentFrameRepair.repairThreshold)
}

/// A settled frame within the effector's landing tolerance has landed: app
/// rounding is neither a repair candidate nor external drift.
func residentFrameRepairLanded(current: Frame, target: Frame) -> Bool {
    Geometry.frameEq(current, target, tol: ResidentEffector.landedTolerance)
}

/// A frame write that outlives the AX messaging timeout returns -25204
/// (kAXErrorCannotComplete) even when the application applies it afterwards: a
/// Catalyst app such as Messages can take longer than the 100 ms budget to lay
/// out a new size. Only a readback separates that late answer from a refusal.
enum ResidentLateFrameWrite {
    enum Attribute: String { case size, position }
    static let pollIntervalMicroseconds: useconds_t = 25_000
    /// How long a timed-out write may take to show in a readback.
    static let budgetNs: UInt64 = 300_000_000

    /// The application answered when the written attribute moved from its value
    /// before the write. Where it stopped (target, clamp) is for the ordinary
    /// readback and landing checks to judge, exactly as after a prompt answer.
    static func answered(_ attribute: Attribute, before: Frame, observed: Frame) -> Bool {
        let tolerance = ResidentEffector.unchangedTolerance
        switch attribute {
        case .size: return abs(observed.w - before.w) > tolerance || abs(observed.h - before.h) > tolerance
        case .position: return abs(observed.x - before.x) > tolerance || abs(observed.y - before.y) > tolerance
        }
    }

    /// Polls `read` until the attribute moved or the budget ends. An application
    /// still busy applying the write times the readback out as well, so a failed
    /// read is "not yet", never the end of the wait; only lost authority is.
    static func awaitAnswer<Readback>(_ attribute: Attribute, before: Frame,
                                      frame: (Readback) -> Frame,
                                      authorized: () -> Bool,
                                      read: () -> Readback?,
                                      now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                                      pause: () -> Void = { usleep(pollIntervalMicroseconds) }) -> Readback? {
        let deadline = now() + budgetNs
        while now() < deadline {
            pause()
            guard authorized() else { return nil }
            if let observed = read(), answered(attribute, before: before, observed: frame(observed)) { return observed }
        }
        return nil
    }
}

/// The sole live setter adapter. One worker and one pending launch bound IO
/// across cancellation; every write rechecks the canonical lifetime/authority.
final class ResidentAXPort: ResidentMinimumEvidencePort, @unchecked Sendable {
    private struct Launch: Sendable {
        let request: ResidentEffectRequest
        let frame: Frame
        let lease: ResidentAXLease
        let completion: @Sendable (String?) -> Void
        var repairing = false
    }
    private struct Readback: Sendable {
        let handle: ProjectionWindowHandle
        let observation: TargetedWindowObservation
        let generation: UInt64
        let completedNanos: UInt64
    }
    private struct FocusReadback: Sendable {
        let generation: UInt64
        let completedNanos: UInt64
    }
    private let queue = DispatchQueue(label: "leylined.ax.effects", qos: .userInitiated)
    private let deadlines = DispatchQueue(label: "leylined.ax.evidence.deadlines")
    private let observationQueue: DispatchQueue
    private let snapshots: TargetedProjectionSnapshot
    private let lock = NSLock()
    private var leases: [String: ResidentAXLease] = [:]
    private var pending: Launch?
    private var workerScheduled = false
    private var idleCallbacks: [@Sendable () -> Void] = []
    var isRequestActive: (@Sendable (ResidentEffectRequest) -> Bool)?
    /// Controller proves current epoch, PID, lifetime, Space/display and topology continuity.
    /// A request's original admission generation is retained evidence, never resolver authority.
    var currentObservationGeneration: (@Sendable (ResidentEffectRequest) -> UInt64?)?
    /// A failed reconcile still reports the final reads and each individual
    /// setter error. Publish this evidence before its terminal failure.
    struct PartialFrame: Sendable {
        let id: String
        let frame: Frame
        let generation: UInt64
        let stamp: UInt64
    }
    var onPartialBatch: (@Sendable (String, [String: String], [PartialFrame]) -> Void)?
    var onFrame: (@Sendable (String, String, Frame, UInt64, UInt64) -> Void)?
    var onMinimumEvidence: (@Sendable (ResidentMinimumEvidence) -> Void)?
    var onFocus: (@Sendable (String, String, UInt64, UInt64) -> Void)?
    var onFocusIssue: (@Sendable (String, UInt64) -> Void)?
    var onDeadline: (@Sendable (UInt64) -> Void)?
    private let enhancedInterface = ResidentEnhancedInterface.live

    init(snapshots: TargetedProjectionSnapshot, observationQueue: DispatchQueue) {
        self.snapshots = snapshots; self.observationQueue = observationQueue
    }

    func cancel(requestID: String) { finish(requestID: requestID) }
    func cancelAll() {
        lock.lock(); let current = Array(leases.values); leases.removeAll(); lock.unlock()
        for lease in current { lease.cancel(); lease.timer?.cancel(); lease.repairTimer?.cancel() }
    }
    func finish(requestID: String) {
        lock.lock(); let lease = leases.removeValue(forKey: requestID); lock.unlock()
        lease?.cancel(); lease?.timer?.cancel(); lease?.repairTimer?.cancel()
    }
    @discardableResult
    func whenIdle(_ callback: @escaping @Sendable () -> Void) -> Bool {
        lock.lock()
        guard idleCallbacks.count < 8 else { lock.unlock(); return false }
        if !workerScheduled && pending == nil { lock.unlock(); callback(); return true }
        idleCallbacks.append(callback)
        lock.unlock()
        return true
    }

    private func allowed(_ launch: Launch) -> Bool {
        !launch.lease.isCancelled && isRequestActive?(launch.request) == true
    }

    private func authorizedGeneration(_ launch: Launch) -> UInt64? {
        guard allowed(launch), let generation = currentObservationGeneration?(launch.request), generation > 0 else { return nil }
        return generation
    }

    private func resolve(_ launch: Launch, windowID: Int64) -> Result<ProjectionWindowHandle, ProjectionObservationFailure> {
        observationQueue.sync {
            guard let generation = authorizedGeneration(launch) else {
                return .failure(.init(code: "effect_observation_generation_unavailable"))
            }
            return snapshots.resolveWindow(windowId: windowID, observerGeneration: generation,
                                           expectedWindowGeneration: launch.request.windowGenerations[String(windowID)])
        }
    }

    /// Both resolver and targeted read run at the same canonical observation-queue generation.
    /// The timestamp/generation travel with the result even if another healthy rebind follows it.
    private func read(_ launch: Launch, windowID: Int64) -> Result<Readback, ProjectionObservationFailure> {
        observationQueue.sync {
            guard let generation = authorizedGeneration(launch) else {
                return .failure(.init(code: "effect_observation_generation_unavailable"))
            }
            let lifetime = launch.request.windowGenerations[String(windowID)]
            switch snapshots.readWindowWithHandle(windowId: windowID, observerGeneration: generation,
                                                expectedWindowGeneration: lifetime) {
            case .failure(let failure): return .failure(failure)
            case .success(let observed):
                return .success(Readback(handle: observed.handle, observation: observed.observation,
                    generation: observed.observerGeneration, completedNanos: observed.completedUptimeNs))
            }
        }
    }

    private func refresh(_ launch: Launch, windowID: Int64) -> Result<ProjectionWindowHandle, ProjectionObservationFailure> {
        observationQueue.sync {
            guard let generation = authorizedGeneration(launch) else {
                return .failure(.init(code: "effect_observation_generation_unavailable"))
            }
            guard let lifetime = launch.request.windowGenerations[String(windowID)] else {
                return .failure(.init(code: "window_lifetime_unavailable"))
            }
            return snapshots.refreshEffectWindow(windowId: windowID, observerGeneration: generation,
                expectedWindowGeneration: lifetime)
        }
    }

    func issue(request: ResidentEffectRequest, frame: Frame,
               completion: @escaping @Sendable (String?) -> Void) {
        let lease = ResidentAXLease()
        let launch = Launch(request: request, frame: frame, lease: lease, completion: completion)
        let timer = DispatchSource.makeTimerSource(queue: deadlines)
        timer.schedule(deadline: .now() + .seconds(1))
        timer.setEventHandler { [weak self, weak lease] in
            guard lease?.isCancelled == false else { return }
            self?.onDeadline?(DispatchTime.now().uptimeNanoseconds)
        }
        lease.timer = timer
        let repairTimer: DispatchSourceTimer? = request.effectKind == .frame ? DispatchSource.makeTimerSource(queue: deadlines) : nil
        repairTimer?.schedule(deadline: .now() + .milliseconds(100))
        repairTimer?.setEventHandler { [weak self, weak lease] in
            guard let self, let lease, !lease.isCancelled else { return }
            var repair = Launch(request: request, frame: frame, lease: lease, completion: completion)
            repair.repairing = true
            lock.lock()
            guard leases[request.requestID] === lease, pending == nil else { lock.unlock(); return }
            pending = repair
            let schedule = !workerScheduled
            workerScheduled = true
            lock.unlock()
            if schedule { queue.async { [self] in drain() } }
        }
        lease.repairTimer = repairTimer
        lock.lock()
        if let pending, !pending.lease.isCancelled {
            lock.unlock(); timer.cancel(); timer.resume(); repairTimer?.cancel(); repairTimer?.resume(); completion("ax_launch_queue_full"); return
        }
        leases[request.requestID] = lease
        pending = launch
        let schedule = !workerScheduled
        workerScheduled = true
        lock.unlock()
        timer.resume()
        repairTimer?.resume()
        if schedule { queue.async { [self] in drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let launch = pending else {
                workerScheduled = false
                let callbacks = idleCallbacks; idleCallbacks.removeAll()
                lock.unlock()
                for callback in callbacks { callback() }
                return
            }
            pending = nil
            lock.unlock()
            perform(launch)
        }
    }

    private func perform(_ launch: Launch) {
        let request = launch.request
        func fail(_ reason: String) { finish(requestID: request.requestID); launch.completion(reason) }
        guard allowed(launch) else { fail("effect_cancelled"); return }
        let targets = request.frameTargets.isEmpty ? [request.windowID: launch.frame] : request.frameTargets
        var resolved: [String: ProjectionWindowHandle] = [:]
        for id in targets.keys.sorted() {
            guard allowed(launch), let windowID = Int64(id) else { fail("window_identity_invalid"); return }
            let result = resolve(launch, windowID: windowID)
            switch result {
            case .failure(let error): fail(error.code); return
            case .success(let handle): resolved[id] = handle
            }
        }
        if request.requiresFocus, resolved[request.windowID] == nil {
            guard let windowID = Int64(request.windowID) else { fail("window_identity_invalid"); return }
            switch resolve(launch, windowID: windowID) {
            case .failure(let failure): fail(failure.code); return
            case .success(let handle): resolved[request.windowID] = handle
            }
        }
        for id in request.stackTopWindowIDs where resolved[id] == nil {
            guard let windowID = Int64(id) else { fail("stack_front_identity_invalid"); return }
            switch resolve(launch, windowID: windowID) {
            case .failure(let failure): fail(failure.code); return
            case .success(let handle): resolved[id] = handle
            }
        }
        if request.effectKind == .focus {
            guard let handle = resolved[request.windowID], allowed(launch) else { fail("focus_target_invalidated"); return }
            switch raiseAndConfirmFocus(launch, handle: handle) {
            case .failure(let failure): fail(failure.code); return
            case .success(let observed):
                launch.completion(nil)
                if let observed, allowed(launch) {
                    onFocus?(request.requestID, request.windowID, observed.generation, observed.completedNanos)
                }
            }
        } else {
            var sizeWrites: [String: ResidentSizeWriteReceipt] = [:]
            var refusedOnce: [String: ResidentMinimumEvidence] = [:]
            var failures: [String: String] = [:]
            // Only a named setter failure during a layout pass is local. Scope
            // loss, lifetime drift, read errors and interactive edits still stop.
            func recordFailure(_ reason: String, id: String) -> Bool {
                guard !launch.repairing, request.actionID == ResidentActionIDs.worldReconcile,
                      targets.count > 1, authorizedGeneration(launch) != nil,
                      ResidentWindowFaults.setterFailurePrefixes.contains(where: reason.hasPrefix),
                      reason.hasSuffix(":window=\(id)") else { fail(reason); return false }
                failures[id] = reason
                return true
            }
            for id in targets.keys.sorted() {
                guard let target = targets[id], let windowID = Int64(id), authorizedGeneration(launch) != nil else {
                    fail("effect_identity_invalidated"); return
                }
                var current: Readback
                switch read(launch, windowID: windowID) {
                case .failure(let failure): fail(failure.code); return
                case .success(let observed): current = observed
                }
                if Geometry.frameEq(current.observation.frame, target, tol: ResidentEffector.unchangedTolerance) { continue }
                let handle: ProjectionWindowHandle
                if launch.repairing {
                    if residentFrameRepairLanded(current: current.observation.frame, target: target) { continue }
                    if let first = launch.lease.minimum(id) {
                        let confirmed = ResidentMinimumEvidence(write: first.write, observed: first.observed,
                            observedGeneration: first.observedGeneration, readCompletedNanos: first.readCompletedNanos,
                            confirmationFrame: current.observation.frame, confirmationGeneration: current.generation,
                            confirmationCompletedNanos: current.completedNanos)
                        if ResidentMinimumLearning.settledClampAxes(confirmed) != nil {
                            onMinimumEvidence?(confirmed)
                            continue
                        }
                        // Unchanged since the first write: the rewrite below can confirm a floor.
                        if Geometry.frameEq(first.observed, current.observation.frame, tol: ResidentEffector.unchangedTolerance) { refusedOnce[id] = first }
                    }
                    guard residentFrameRepairCandidate(initial: launch.lease.initialFrame(id),
                                                       current: current.observation.frame, target: target) else {
                        fail("effect_repair_geometry_drift"); return
                    }
                    switch refresh(launch, windowID: windowID) {
                    case .failure(let failure): fail(failure.code); return
                    case .success:
                        switch read(launch, windowID: windowID) {
                        case .failure(let failure): fail(failure.code); return
                        case .success(let freshRead): current = freshRead
                        }
                        if residentFrameRepairLanded(current: current.observation.frame, target: target) { continue }
                        guard residentFrameRepairCandidate(initial: launch.lease.initialFrame(id),
                                                           current: current.observation.frame, target: target) else {
                            fail("effect_repair_geometry_drift"); return
                        }
                        handle = current.handle
                    }
                } else { handle = current.handle }
                guard let identity = liveProjectionAXWindowIdentity(handle.element),
                      identity.windowId == CGWindowID(handle.windowId), identity.pid == handle.pid else {
                    fail("effect_identity_invalidated"); return
                }
                // Restored when this window's writes end, including every failure return.
                let suspended = enhancedInterface.suspend(handle.pid)
                if suspended {
                    recordAXWrite(launch, windowID: id, operation: "suspend_enhanced_interface", timestamp: DispatchTime.now().uptimeNanoseconds)
                }
                defer {
                    if suspended {
                        enhancedInterface.restore(handle.pid)
                        recordAXWrite(launch, windowID: id, operation: "restore_enhanced_interface", timestamp: DispatchTime.now().uptimeNanoseconds)
                    }
                }
                let before = current.observation.frame, unchanged = ResidentEffector.unchangedTolerance
                var move = abs(before.x - target.x) > unchanged || abs(before.y - target.y) > unchanged
                let resize = abs(before.w - target.w) > unchanged || abs(before.h - target.h) > unchanged
                var position = CGPoint(x: abs(before.x - target.x) <= unchanged ? before.x : target.x,
                                       y: abs(before.y - target.y) <= unchanged ? before.y : target.y)
                var size = CGSize(width: abs(before.w - target.w) <= unchanged ? before.w : target.w,
                                  height: abs(before.h - target.h) <= unchanged ? before.h : target.h)
                guard let sizeValue = AXValueCreate(.cgSize, &size), let positionValue = AXValueCreate(.cgPoint, &position) else {
                    fail("ax_frame_value_creation_failed"); return
                }
                guard authorizedGeneration(launch) != nil else { fail("effect_observation_generation_unavailable"); return }
                var positionIssued = false
                // After -25204, poll for the application's late answer. True (with
                // `current` holding the answering readback) when the written attribute moved.
                func answeredLate(_ attribute: ResidentLateFrameWrite.Attribute, before: Frame, issued: UInt64) -> Bool {
                    let waitStart = DispatchTime.now().uptimeNanoseconds
                    var reads = 0, failedReads = 0
                    let observed = ResidentLateFrameWrite.awaitAnswer(attribute, before: before,
                        frame: { (readback: Readback) in readback.observation.frame },
                        authorized: { authorizedGeneration(launch) != nil },
                        read: {
                            reads += 1
                            if case .success(let readback) = read(launch, windowID: windowID) { return readback }
                            failedReads += 1; return nil
                        })
                    let outcome = observed != nil ? "answered" : authorizedGeneration(launch) == nil ? "authority_lost" : "unanswered"
                    let ended = DispatchTime.now().uptimeNanoseconds
                    // Every timed-out frame write is visible, answered or not.
                    ResidentPerformanceTrace.shared.record("ax_write_timed_out", fields: [
                        "request_id": .string(request.requestID), "window_id": .string(id),
                        "operation": .string(attribute == .size ? "set_size" : "set_position"),
                        "error": .int(Int64(AXError.cannotComplete.rawValue)), "outcome": .string(outcome),
                        "setter_ns": .int(Int64(clamping: waitStart &- issued)), "wait_ns": .int(Int64(clamping: ended &- waitStart)),
                        "reads": .int(Int64(reads)), "failed_reads": .int(Int64(failedReads)),
                        "before_frame": before.json, "target_frame": target.json,
                        "observed_frame": observed.map { $0.observation.frame.json } ?? .null,
                        "boundary": .string("late_answer_readback")], timestamp: ended)
                    guard let observed else { return false }
                    current = observed
                    return true
                }
                func issuePosition() -> String? {
                    guard authorizedGeneration(launch) != nil else { return "effect_invalidated_between_frame_writes" }
                    guard let identity = liveProjectionAXWindowIdentity(current.handle.element),
                          identity.windowId == CGWindowID(handle.windowId), identity.pid == handle.pid else {
                        return "effect_identity_invalidated"
                    }
                    let issueStamp = DispatchTime.now().uptimeNanoseconds, positionBefore = current.observation.frame
                    let error = AXUIElementSetAttributeValue(current.handle.element, kAXPositionAttribute as CFString, positionValue)
                    if error == .success {
                        recordAXWrite(launch, windowID: id, operation: "set_position", timestamp: issueStamp)
                    } else {
                        guard error == .cannotComplete, answeredLate(.position, before: positionBefore, issued: issueStamp) else {
                            return "ax_position_issue_failed:\(error.rawValue):window=\(id)"
                        }
                        recordAXWrite(launch, windowID: id, operation: "set_position", timestamp: issueStamp,
                                      boundary: "late_answer_readback")
                    }
                    positionIssued = true
                    // Read the moved rectangle before sizing: a growth
                    // using the old origin can be clamped at display edges.
                    switch read(launch, windowID: windowID) {
                    case .failure(let failure): return failure.code
                    case .success(let observed): current = observed
                    }
                    return nil
                }
                func issueSize(intermediate: AXValue? = nil) -> String? {
                    guard authorizedGeneration(launch) != nil else { return "effect_invalidated_between_frame_writes" }
                    guard let identity = liveProjectionAXWindowIdentity(current.handle.element),
                          identity.windowId == CGWindowID(handle.windowId), identity.pid == handle.pid else {
                        return "effect_identity_invalidated"
                    }
                    let issueStamp = DispatchTime.now().uptimeNanoseconds, sizeBefore = current.observation.frame
                    let sizeError = AXUIElementSetAttributeValue(current.handle.element, kAXSizeAttribute as CFString, intermediate ?? sizeValue)
                    if sizeError == .success {
                        recordAXWrite(launch, windowID: id, operation: "set_size", timestamp: issueStamp)
                    } else {
                        guard sizeError == .cannotComplete, answeredLate(.size, before: sizeBefore, issued: issueStamp) else {
                            return "ax_size_issue_failed:\(sizeError.rawValue):window=\(id)"
                        }
                        recordAXWrite(launch, windowID: id, operation: "set_size", timestamp: issueStamp,
                                      boundary: "late_answer_readback")
                    }
                    // Only the requested size may supply minimum evidence.
                    if intermediate != nil { return nil }
                    if let generation = authorizedGeneration(launch),
                       let lifetime = request.windowGenerations[id], lifetime > 0,
                       let space = request.windowSpaceKeys[id], let display = request.windowDisplayIDs[id],
                       let epoch = request.observerEpoch, !epoch.isEmpty,
                       request.windowPids[id] == Int64(handle.pid) {
                        var axes: Set<ResidentMinimumAxis> = []
                        if abs(before.w - target.w) > unchanged { axes.insert(.width) }
                        if abs(before.h - target.h) > unchanged { axes.insert(.height) }
                        sizeWrites[id] = ResidentSizeWriteReceipt(requestID: request.requestID, windowID: id,
                            ownerPID: Int64(handle.pid), windowGeneration: lifetime, observerEpoch: epoch,
                            observerGeneration: generation, spaceKey: space, displayID: display,
                            topologyRevision: request.topologyRevision, before: before, requested: target,
                            axes: axes, completedNanos: DispatchTime.now().uptimeNanoseconds)
                    }
                    return nil
                }
                // Growth needs its legal anchor first. Shrink before moving;
                // then read the actual size/origin because AppKit may constrain
                // or re-anchor the window while applying the size change.
                if resize && move && target.w >= before.w && target.h >= before.h {
                    if let error = issuePosition() {
                        guard recordFailure(error, id: id) else { return }
                        continue
                    }
                }
                var needsFinalSize = false
                if resize {
                    if let error = issueSize() {
                        guard recordFailure(error, id: id) else { return }
                        continue
                    }
                    switch read(launch, windowID: windowID) {
                    case .failure(let failure): fail(failure.code); return
                    case .success(let observed):
                        current = observed
                        if !launch.repairing, request.actionID == ResidentActionIDs.worldReconcile,
                           var bridge = residentShrinkBridge(before: before, observed: observed.observation.frame, target: target),
                           let value = AXValueCreate(.cgSize, &bridge) {
                            if let error = issueSize(intermediate: value) {
                                guard recordFailure(error, id: id) else { return }
                                continue
                            }
                            needsFinalSize = true
                        }
                        move = abs(observed.observation.frame.x - target.x) > unchanged
                            || abs(observed.observation.frame.y - target.y) > unchanged
                        ResidentPerformanceTrace.shared.record("size_readback", fields: [
                            "request_id": .string(request.requestID), "window_id": .string(id),
                            "before_frame": before.json, "observed_frame": observed.observation.frame.json,
                            "target_frame": target.json, "position_correction_required": .bool(move),
                            "observer_epoch": request.observerEpoch.map(JSONValue.string) ?? .null,
                            "observer_generation": .int(Int64(clamping: observed.generation)),
                            "boundary": .string("resident_scoped_ax_readback")], timestamp: observed.completedNanos)
                    }
                }
                guard authorizedGeneration(launch) != nil else { fail("effect_invalidated_between_frame_writes"); return }
                if move {
                    if let error = issuePosition() {
                        guard recordFailure(error, id: id) else { return }
                        continue
                    }
                }
                // Cocoa AX position setters can replay their cached size. A
                // growth anchor still counts when readback says no final move
                // is needed: the earlier size may have used the old origin.
                if resize && (positionIssued || needsFinalSize) {
                    if let error = issueSize() {
                        guard recordFailure(error, id: id) else { return }
                        continue
                    }
                }
            }
            if let first = failures.keys.sorted().first, let reason = failures[first] {
                var partial: [PartialFrame] = []
                // Read healthy targets first. A setter that timed out must not
                // consume the remaining budget before any peer can be proved.
                let sorted = targets.keys.sorted()
                for id in sorted.filter({ failures[$0] == nil }) + sorted.filter({ failures[$0] != nil }) {
                    guard let windowID = Int64(id), authorizedGeneration(launch) != nil else {
                        fail("effect_identity_invalidated"); return
                    }
                    if case .success(let result) = read(launch, windowID: windowID) {
                        partial.append(PartialFrame(id: id, frame: result.observation.frame, generation: result.generation,
                            stamp: result.completedNanos))
                    }
                }
                guard authorizedGeneration(launch) != nil else { fail("effect_identity_invalidated"); return }
                onPartialBatch?(request.requestID, failures, partial)
                fail(reason)
                return
            }
            var observed: [(String, Readback)] = []
            for id in targets.keys.sorted() {
                guard let windowID = Int64(id) else { fail("window_identity_invalid"); return }
                switch read(launch, windowID: windowID) {
                case .failure(let failure): fail(failure.code); return
                case .success(let readback): observed.append((id, readback))
                }
            }
            var focus: FocusReadback?
            for id in request.stackTopWindowIDs where !(request.requiresFocus && id == request.windowID) {
                guard let handle = resolved[id] else { fail("stack_front_identity_invalid"); return }
                switch raiseAndConfirmFocus(launch, handle: handle, finalFocus: false) {
                case .failure(let failure): fail(failure.code); return
                case .success: break
                }
            }
            if request.requiresFocus {
                guard let handle = resolved[request.windowID] else { fail("focus_target_invalidated"); return }
                switch raiseAndConfirmFocus(launch, handle: handle) {
                case .failure(let failure): fail(failure.code); return
                case .success(let observed): focus = observed
                }
            }
            launch.completion(nil)
            if !launch.repairing { launch.lease.remember(Dictionary(uniqueKeysWithValues: observed.map { ($0.0, $0.1.observation.frame) })) }
            for (id, readback) in observed {
                guard allowed(launch) else { return }
                if let first = refusedOnce[id], sizeWrites[id] != nil, Int64(readback.handle.pid) == first.write.ownerPID,
                   let confirmed = ResidentMinimumLearning.repeatedRefusal(first, rewriteRead: readback.observation.frame,
                       generation: readback.generation, completedNanos: readback.completedNanos) {
                    onMinimumEvidence?(confirmed)
                } else if let write = sizeWrites[id], Int64(readback.handle.pid) == write.ownerPID {
                    let evidence = ResidentMinimumEvidence(write: write, observed: readback.observation.frame,
                        observedGeneration: readback.generation, readCompletedNanos: readback.completedNanos)
                    launch.lease.rememberMinimum(id, evidence)
                    onMinimumEvidence?(evidence)
                }
                onFrame?(request.requestID, id, readback.observation.frame, readback.generation, readback.completedNanos)
            }
            if let focus, allowed(launch) { onFocus?(request.requestID, request.windowID, focus.generation, focus.completedNanos) }
        }
    }

    /// The single focus-write path is shared by navigation and frame-plus-focus
    /// member selection. Readback is independent of the successful raise call.
    private func raiseAndConfirmFocus(_ launch: Launch, handle: ProjectionWindowHandle,
                                     finalFocus: Bool = true) -> Result<FocusReadback?, ProjectionObservationFailure> {
        guard allowed(launch) else { return .failure(.init(code: "focus_target_invalidated")) }
        if finalFocus { onFocusIssue?(launch.request.requestID, DispatchTime.now().uptimeNanoseconds) }
        let app = AXUIElementCreateApplication(handle.pid)
        let timeoutError = AXUIElementSetMessagingTimeout(app, TargetedProjectionSnapshot.axReadTimeoutSeconds)
        guard timeoutError == .success else { return .failure(.init(code: "ax_focus_timeout_configuration_failed:\(timeoutError.rawValue)")) }
        guard authorizedGeneration(launch) != nil else { return .failure(.init(code: "effect_observation_generation_unavailable")) }
        let frontmostStamp = DispatchTime.now().uptimeNanoseconds
        let frontmostError = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        guard frontmostError == .success else { return .failure(.init(code: "ax_frontmost_issue_failed:\(frontmostError.rawValue)")) }
        recordAXWrite(launch, windowID: launch.request.windowID, operation: "set_frontmost", timestamp: frontmostStamp)
        guard authorizedGeneration(launch) != nil else { return .failure(.init(code: "effect_invalidated_before_focus_raise")) }
        let raiseStamp = DispatchTime.now().uptimeNanoseconds
        let raiseError = AXUIElementPerformAction(handle.element, kAXRaiseAction as CFString)
        guard raiseError == .success else { return .failure(.init(code: "ax_raise_issue_failed:\(raiseError.rawValue)")) }
        recordAXWrite(launch, windowID: launch.request.windowID, operation: "raise", timestamp: raiseStamp)
        return confirmFocus(launch, windowID: handle.windowId)
    }

    /// `late_answer_readback`: the setter timed out (-25204) and a readback then
    /// showed the application applying it.
    private func recordAXWrite(_ launch: Launch, windowID: String, operation: String, timestamp: UInt64,
                               boundary: String = "successful_actual_ax_call") {
        let request = launch.request
        ResidentPerformanceTrace.shared.record("ax_write_issued", fields: ["request_id": .string(request.requestID),
            "action_id": .string(request.actionID), "operation": .string(operation),
            "boundary": .string(boundary), "window_id": .string(windowID),
            "pid": request.windowPids[windowID].map(JSONValue.int) ?? .null,
            "window_generation": request.windowGenerations[windowID].map { .int(Int64(clamping: $0)) } ?? .null,
            "observer_epoch": request.observerEpoch.map(JSONValue.string) ?? .null,
            "requested_observer_generation": .int(Int64(clamping: request.observerGeneration)),
            "observer_generation": authorizedGeneration(launch).map { .int(Int64(clamping: $0)) } ?? .null,
            "space_key": request.windowSpaceKeys[windowID].map(JSONValue.string) ?? .null,
            "display_id": request.windowDisplayIDs[windowID].map(JSONValue.string) ?? .null,
            "topology_revision": .int(Int64(clamping: request.topologyRevision))], timestamp: timestamp)
    }

    private func confirmFocus(_ launch: Launch, windowID: Int64) -> Result<FocusReadback?, ProjectionObservationFailure> {
        observationQueue.sync {
            let request = launch.request
            guard let generation = authorizedGeneration(launch) else {
                return .failure(.init(code: "effect_observation_generation_unavailable"))
            }
            let handle: ProjectionWindowHandle
            switch snapshots.resolveWindow(windowId: windowID, observerGeneration: generation,
                                           expectedWindowGeneration: request.windowGenerations[String(windowID)]) {
            case .failure(let failure): return .failure(failure)
            case .success(let resolved): handle = resolved
            }
            let system = AXUIElementCreateSystemWide()
            guard AXUIElementSetMessagingTimeout(system, TargetedProjectionSnapshot.axReadTimeoutSeconds) == .success else { return .success(nil) }
            var rawApp: CFTypeRef?
            guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &rawApp) == .success,
                  let rawApp, CFGetTypeID(rawApp) == AXUIElementGetTypeID() else { return .success(nil) }
            let app = unsafeDowncast(rawApp, to: AXUIElement.self)
            var pid: pid_t = 0
            guard AXUIElementGetPid(app, &pid) == .success, pid == handle.pid,
                  AXUIElementSetMessagingTimeout(app, TargetedProjectionSnapshot.axReadTimeoutSeconds) == .success else { return .success(nil) }
            var rawWindow: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &rawWindow) == .success,
                  let rawWindow, CFGetTypeID(rawWindow) == AXUIElementGetTypeID(),
                  let identity = liveProjectionAXWindowIdentity(unsafeDowncast(rawWindow, to: AXUIElement.self)),
                  identity.windowId == CGWindowID(handle.windowId), identity.pid == handle.pid else { return .success(nil) }
            guard authorizedGeneration(launch) == generation else {
                return .failure(.init(code: "effect_observation_generation_changed_during_focus_read"))
            }
            return .success(FocusReadback(generation: generation, completedNanos: DispatchTime.now().uptimeNanoseconds))
        }
    }
}
