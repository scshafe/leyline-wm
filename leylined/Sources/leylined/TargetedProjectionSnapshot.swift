// @canonical targeted_projection_observation -- notification identity, frame,
// structural eligibility, and independently observed per-display Space context.
// Related: AccessibilityFocusObserver and ProjectionInputFeed. No AX setters,
// external processes, normal-state file reads, or ordinary window enumeration.
import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import LeylineModel

/// A serial observation lane owns this object. Every ordinary event reads its
/// exact target. A complete cache additionally requires all-app lifecycle
/// registration and an independently observed Space for every eligible window.
final class TargetedProjectionSnapshot: @unchecked Sendable {
    static let effectRefreshMessageBudgetNs: UInt64 = 100_000_000
    static let effectRefreshTotalBudgetNs: UInt64 = 200_000_000
    static let axMessageBudgetNs: UInt64 = 100_000_000
    /// The per-message cap in the unit the AX messaging timeout takes.
    static let axReadTimeoutSeconds = Float(Double(axMessageBudgetNs) / 1e9)
    static let axTotalReadBudgetNs: UInt64 = 200_000_000
    /// A cached frame that still matches the live window within a point is the same window.
    static let frameContinuityTolerance = 1.0
    private let trusted: @Sendable () -> Bool
    private let sessionAvailable: @Sendable () -> Bool
    private let sessionGeneration: @Sendable () -> UInt64
    private let reader: any TargetedProjectionWindowReading
    private let spaces: any ProjectionSpaceObserving
    private let spaceEnabled: @Sendable (String) -> Bool
    private let displayTopologyReader: ProjectionDisplayTopologyRead
    private let identityIsCurrent: @Sendable (ProjectionWindowHandle) -> Bool
    private let identityProof: @Sendable (ProjectionWindowHandle) -> Result<Bool, ProjectionObservationFailure>
    private let elementsMatch: @Sendable (AXUIElement, AXUIElement) -> Bool
    private let worldObserver: (any ProjectionWorldObserving)?
    var onWorldEvent: (@Sendable (AccessibilityFocusEvent) -> Void)? {
        didSet {
            worldEventLock.lock()
            worldEventDelivery = onWorldEvent
            worldEventLock.unlock()
            worldObserver?.onEvent = { [weak self] in self?.forwardWorldEvent($0) }
        }
    }
    // Lifecycle sources survive foreground/Space feed rebindings. The lock is
    // only the callback-to-serial-lane bridge; window authority stays on that lane.
    private let worldEventLock = NSLock()
    private var worldEventDelivery: (@Sendable (AccessibilityFocusEvent) -> Void)?
    private var worldObserverGeneration: UInt64 = 0
    private var worldFeedGeneration: UInt64 = 0
    private var worldObservationActive = false
    private var handles: [Int64: ProjectionWindowHandle] = [:]
    private var cachedWindows: [Int64: JSONObject] = [:]
    private var ownerPids: Set<pid_t> = []
    private var observedOwnerPids: Set<pid_t> = []
    private var coveredWindowIds: Set<Int64> = []
    /// Only a fresh sweep may re-admit an isolated owner or display.
    private var isolatedOwners: [pid_t: String] = [:]
    private var isolatedDisplays: [String: String] = [:]
    private var sampledWindowIds: Set<Int64>?
    private var unreadThisSweep = Set<Int64>()
    private var cachedTopology: [JSONValue] = []
    private var usableDisplayFrames: [String: Frame] = [:]
    private var focusId: Int64?
    private struct WindowLifetime {
        let pid: pid_t
        let generation: UInt64
    }
    private var windowLifetimes: [Int64: WindowLifetime] = [:]
    private var nextWindowLifetime: UInt64 = 0
    /// @canonical window_set_aside -- windows a layout pass gave up on, by window ID.
    /// Such a window is observed like any other and is not eligible, so every reader
    /// of the row leaves it where it stands. The entry ends with the window, with its
    /// application, a post-cooldown activation or an operator start.
    private struct SetAside: Sendable {
        let pid: pid_t
        let reason: String
        let since: UInt64
    }
    private var setAside: [Int64: SetAside] = [:]
    static let setAsideCapacity = 64
    /// Failures attributed to a specific window over successive full reads.
    private var unreadable: ProjectionUnreadableWindows
    private var latestTargetObservation: JSONObject = [:]
    private var observerGeneration: UInt64 = 0
    private var worldComplete = false
    private var worldFailure: ProjectionObservationFailure? = .init(code: "world_not_seeded")
    private var count: Int64 = 0
    private var fullEnumerations: Int64 = 0
    private var targetedReads: Int64 = 0
    private var failures: Int64 = 0
    private var spaceBaselines: Int64 = 0
    private var displayEnumerations: Int64 = 0
    private var effectHandleRefreshes: Int64 = 0
    private let auditLock = NSLock()
    private var auditActivityRevision: UInt64 = 0
    private var auditEnumerations: Int64 = 0
    private var auditReads: Int64 = 0
    private var auditDisplays: Int64 = 0
    private func markAuditActivity() { auditLock.lock(); auditActivityRevision &+= 1; auditLock.unlock() }
    private var currentAuditRevision: UInt64 { auditLock.lock(); defer { auditLock.unlock() }; return auditActivityRevision }

    /// The canonical lane freezes one valid cohort; collection is strictly read-only and guarded
    /// before each backend call. An unsupported backend cannot certify a clean audit.
    func makeCacheAuditSeed(observerGeneration: UInt64, observationEpoch: UInt64) -> Result<ProjectionCacheAuditSeed, ProjectionObservationFailure> {
        guard sessionAvailable(), trusted(), worldComplete, worldObservationActive, self.observerGeneration == observerGeneration else {
            return .failure(.init(code: "cache_audit_authority_unavailable"))
        }
        guard reader.supportsCacheAudit, let spaceProbe = spaces.makeAuditProbe() else { return .failure(.init(code: "cache_audit_backend_unsupported")) }
        let revision = currentAuditRevision, session = sessionGeneration(), owners = ownerPids
        let observed = cachedWindows, retained = handles, reader = reader, matches = elementsMatch
        let unavailable = Set(isolatedOwners.keys)
        let topologyReader = displayTopologyReader, topology = cachedTopology, usable = usableDisplayFrames
        let aside = setAside, unread = unreadable.tolerated.union(unreadThisSweep)
        let ignored = retained.values.filter { handle in
            guard let record = observed[handle.windowId], let role = record["role"]?.stringValue, let subrole = record["subrole"]?.stringValue else { return false }
            return role != "AXWindow" || subrole != "AXStandardWindow"
        }
        let expected = Set(observed.filter { $0.value["eligible"]?.boolValue == true }.map(\.key))
        guard !expected.isEmpty else { return .failure(.init(code: "cache_audit_empty_cohort_unsupported")) }
        guard expected.allSatisfy({ id in
            guard let handle = retained[id], let lifetime = windowLifetimes[id], let record = observed[id] else { return false }
            return coveredWindowIds.contains(id) && lifetime.pid == handle.pid && lifetime.generation > 0
                && record["window_generation"]?.intValue == Int64(clamping: lifetime.generation)
        }) else { return .failure(.init(code: "cache_audit_lifetime_authority_unavailable")) }
        let alive: @Sendable () -> Bool = { [self] in
            currentAuditRevision == revision && sessionAvailable() && sessionGeneration() == session && trusted()
        }
        return .success(.init(observerGeneration: observerGeneration, sessionGeneration: session, observationEpoch: observationEpoch,
            activityRevision: revision, isCurrent: alive, collect: { beforeCall, recordCost in
                var enumerations: Int64 = 0, reads: Int64 = 0, displays: Int64 = 0
                func failed(_ failure: ProjectionObservationFailure) -> ProjectionCacheAuditProbe { .init(failure: failure, enumerations: enumerations, reads: reads, displayEnumerations: displays) }
                if let failure = beforeCall() { return failed(failure) }
                displays = 1; recordCost(enumerations, reads, displays)
                switch topologyReader(usable, beforeCall) {
                case .failure(let failure): return failed(failure)
                case .success(let current):
                    guard current == topology else { return failed(.init(code: "cache_audit_topology_changed")) }
                }
                enumerations = 1; recordCost(enumerations, reads, displays)
                let inventory: ProjectionWindowInventory
                switch reader.auditInventory(ignored: ignored, tolerating: unread, beforeExternalCall: beforeCall) {
                case .failure(let failure): return failed(failure)
                case .success(let value): inventory = value
                }
                guard inventory.ownerPids == owners,
                      Set(inventory.unavailableOwners.keys).isSubset(of: unavailable) else {
                    return failed(.init(code: "cache_audit_owner_cohort_changed"))
                }
                var actual: Set<Int64> = []
                // A window the cached world was completed without has no row to
                // compare; the next full read admits it if it has become readable.
                for handle in inventory.handles.sorted(by: { $0.windowId < $1.windowId }) where inventory.visibleWindowIds.contains(handle.windowId)
                    && !inventory.ignoredWindowIds.contains(handle.windowId) && !unread.contains(handle.windowId)
                    && !unavailable.contains(handle.pid) {
                    if let failure = beforeCall() { return failed(failure) }
                    reads += 1; recordCost(enumerations, reads, displays)
                    let window: TargetedWindowObservation
                    switch reader.auditRead(handle: handle, beforeExternalCall: beforeCall) {
                    case .failure(let failure): return failed(failure)
                    case .success(let value): window = value
                    }
                    guard window.windowId == handle.windowId, window.pid == handle.pid else { return failed(.init(code: "cache_audit_read_identity_changed")) }
                    let facts: JSONObject = ["role": .string(window.role), "subrole": .string(window.subrole),
                        "resizable": .bool(window.resizable), "app": .string(window.appName), "title": .string(window.title)]
                    let setAside = aside[window.windowId].flatMap { $0.pid == window.pid ? $0.reason : nil }
                    if !Self.eligible(window, facts: facts, setAside: setAside) { continue }
                    guard actual.insert(window.windowId).inserted, let prior = retained[window.windowId],
                          prior.pid == window.pid, matches(prior.element, handle.element), let record = observed[window.windowId] else {
                        return failed(.init(code: "cache_audit_new_or_changed_identity"))
                    }
                    switch spaceProbe(window.windowId, beforeCall) {
                    case .failure(let failure): return failed(failure)
                    case .success(let context):
                        guard context.visible, context.key == record["space_key"]?.stringValue,
                              context.displayId == record["display_id"]?.stringValue else { return failed(.init(code: "cache_audit_space_changed")) }
                    }
                    guard let priorFrame = Frame.from(record["frame"]), Geometry.frameEq(priorFrame, window.frame, tol: Self.frameContinuityTolerance) else {
                        return failed(.init(code: "cache_audit_frame_changed"))
                    }
                }
                if let failure = beforeCall() { return failed(failure) }
                guard actual == expected else { return failed(.init(code: "cache_audit_managed_cohort_changed")) }
                return .init(failure: nil, enumerations: enumerations, reads: reads, displayEnumerations: displays)
            }))
    }

    /// Observation-lane completion. A clean audit publishes evidence only; uncertain current
    /// evidence fences authority and requests the existing explicit recovery, never a layout replay.
    func finishCacheAudit(seed: ProjectionCacheAuditSeed, probe: ProjectionCacheAuditProbe) -> JSONObject {
        fullEnumerations += probe.enumerations; targetedReads += probe.reads
        auditEnumerations += probe.enumerations; auditReads += probe.reads
        displayEnumerations += probe.displayEnumerations; auditDisplays += probe.displayEnumerations
        let current = seed.isCurrent() && self.observerGeneration == seed.observerGeneration
        let superseded = !current || probe.failure?.code == "cache_audit_superseded"
        let status = superseded ? "superseded" : probe.failure == nil ? "clean" : "failed"
        var delta: JSONObject = ["event": .string("cache_audit_completed"), "cache_audit_requires_recovery": .bool(false), "cache_integrity": .object([
            "status": .string(status), "failure_code": probe.failure.map { .string($0.code) } ?? .null,
            "enumeration_count": .int(auditEnumerations), "targeted_read_count": .int(auditReads),
            "display_enumeration_count": .int(auditDisplays),
            "observer_generation": .int(Int64(clamping: seed.observerGeneration)), "session_generation": .int(Int64(clamping: seed.sessionGeneration)),
            "observation_epoch": .int(Int64(clamping: seed.observationEpoch)), "activity_revision": .int(Int64(clamping: seed.activityRevision))])]
        if !superseded, let failure = probe.failure {
            markAuditActivity(); revokeWorldObservation(failure, generation: seed.observerGeneration)
            delta["focus"] = .null
            delta["observation"] = .object(["world_complete": .bool(false), "failure_code": .string(failure.code), "world_failure_code": .string(failure.code),
                "session_generation": .int(Int64(clamping: sessionGeneration()))])
            delta["cache_audit_requires_recovery"] = .bool(true)
        }
        return delta
    }

    convenience init(trustedProvider: @escaping @Sendable () -> Bool,
                     spaceEnabled: @escaping @Sendable (String) -> Bool = { _ in true },
                     sessionAvailable: @escaping @Sendable () -> Bool = { true },
                     sessionGeneration: @escaping @Sendable () -> UInt64 = { 0 }) {
        let spaces = IndependentProjectionSpaceObserver()
        self.init(trusted: trustedProvider,
                  reader: LiveTargetedProjectionWindowReader(sessionAvailable: sessionAvailable,
                      nonDesktopOnly: { [spaces] in spaces.nonDesktopOnlyWindowIds($0) },
                      windowParents: { [spaces] in spaces.windowParents($0) }),
                  spaces: spaces, spaceEnabled: spaceEnabled,
                  worldObserver: AccessibilityWorldObserver(trustedProvider: { trustedProvider() && sessionAvailable() }),
                  sessionAvailable: sessionAvailable, sessionGeneration: sessionGeneration)
    }

    init(trusted: @escaping @Sendable () -> Bool,
         reader: any TargetedProjectionWindowReading,
         spaces: any ProjectionSpaceObserving,
         spaceEnabled: @escaping @Sendable (String) -> Bool = { _ in true },
         worldObserver: (any ProjectionWorldObserving)? = nil,
         identityIsCurrent: (@Sendable (ProjectionWindowHandle) -> Bool)? = nil,
         elementsMatch: @escaping @Sendable (AXUIElement, AXUIElement) -> Bool = { CFEqual($0, $1) },
         sessionAvailable: @escaping @Sendable () -> Bool = { true },
         sessionGeneration: @escaping @Sendable () -> UInt64 = { 0 },
         displayTopologyReader: @escaping ProjectionDisplayTopologyRead = projectionReadDisplayTopology,
         unreadableGraceNanos: UInt64 = ProjectionUnreadableWindows.graceNanos) {
        self.trusted = trusted
        self.unreadable = ProjectionUnreadableWindows(graceNanos: unreadableGraceNanos)
        self.sessionAvailable = sessionAvailable
        self.sessionGeneration = sessionGeneration
        self.reader = reader
        self.spaces = spaces
        self.spaceEnabled = spaceEnabled
        self.displayTopologyReader = displayTopologyReader
        self.worldObserver = worldObserver
        let proof: @Sendable (ProjectionWindowHandle) -> Result<Bool, ProjectionObservationFailure>
        if let identityIsCurrent { proof = { .success(identityIsCurrent($0)) } }
        else { proof = { handle in
            liveProjectionAXWindowIdentityResult(handle.element).map {
                $0 == ProjectionAXWindowIdentity(windowId: CGWindowID(handle.windowId), pid: handle.pid)
            }
        } }
        self.identityProof = proof
        self.identityIsCurrent = { handle in
            if case .success(true) = proof(handle) { return true }
            return false
        }
        self.elementsMatch = elementsMatch
    }

    private func forwardWorldEvent(_ event: AccessibilityFocusEvent) {
        worldEventLock.lock()
        let delivery = worldEventDelivery
        let feedGeneration = worldFeedGeneration
        let admitted = worldObservationActive && event.generation == worldObserverGeneration
        worldEventLock.unlock()
        guard admitted, sessionAvailable() else { return }
        delivery?(AccessibilityFocusEvent(kind: event.kind, pid: event.pid, generation: feedGeneration,
            windowGeneration: event.windowGeneration, element: event.element, windowId: event.windowId,
            receiptUptimeNs: event.receiptUptimeNs, isWorldObservation: true, degradedReason: event.degradedReason,
            sourceObserverGeneration: event.generation))
    }

    private func updateWorldFeedGeneration(_ generation: UInt64) {
        worldEventLock.lock()
        worldFeedGeneration = generation
        worldEventLock.unlock()
    }

    /// A stopped source cannot distinguish a survivor from same-PID ID reuse.
    /// Retire its tokens before recovery, including windows absent from a cache.
    private func revokeWorldObservation(_ failure: ProjectionObservationFailure, generation: UInt64) {
        worldEventLock.lock()
        worldObservationActive = false
        worldFeedGeneration = generation
        worldEventLock.unlock()
        worldObserver?.stop(generation: worldObserverGeneration)
        worldComplete = false
        worldFailure = failure
        focusId = nil
        cachedWindows.removeAll()
        handles.removeAll()
        ownerPids.removeAll()
        observedOwnerPids.removeAll()
        coveredWindowIds.removeAll()
        isolatedOwners.removeAll()
        isolatedDisplays.removeAll()
        sampledWindowIds = nil
        unreadThisSweep.removeAll()
        windowLifetimes.removeAll()
    }

    /// Retire a window and record the failure that leaves the world incomplete.
    private func failWindow(_ id: Int64, _ failure: ProjectionObservationFailure) -> ProjectionObservationFailure {
        retireWindow(id)
        worldComplete = false
        worldFailure = failure
        return failure
    }

    /// The session-lock failure when the session changed or locked since `session`; nil while it is current.
    private func sessionFence(_ session: UInt64) -> ProjectionObservationFailure? {
        guard sessionAvailable(), sessionGeneration() == session else {
            sessionUnavailable()
            return .init(code: "session_locked")
        }
        return nil
    }

    private func retireWindow(_ id: Int64) {
        windowLifetimes.removeValue(forKey: id)
        handles.removeValue(forKey: id)
        cachedWindows.removeValue(forKey: id)
        coveredWindowIds.remove(id)
        if focusId == id { focusId = nil }
    }

    /// Whether a layout pass gave up on this exact window.
    private func setAsideReason(windowId: Int64, pid: pid_t) -> String? {
        setAside[windowId].flatMap { $0.pid == pid ? $0.reason : nil }
    }

    /// @canonical projection_window_eligible -- the one decision that a read window is
    /// tiled: it can be moved, is on screen and not minimized, has a tileable shape and
    /// has not been set aside. The cached row, the cache audit and the ignored-row
    /// validation all ask here.
    private static func eligible(_ window: TargetedWindowObservation, facts: JSONObject, setAside: String?) -> Bool {
        window.movable && !window.minimized && window.onscreen && setAside == nil && Autotile.tileable(.object(facts))
    }

    /// Observation lane. Gives up on one window: its cached row stops being eligible
    /// now, and every later read keeps it so. False when the window is not a cached
    /// eligible window of that process, so a stale fault sets nothing aside.
    func setWindowAside(windowId: Int64, pid: pid_t, reason: String) -> Bool {
        guard var row = cachedWindows[windowId], row["pid"]?.intValue == Int64(pid),
              row["eligible"]?.boolValue == true else { return false }
        // A record for a window no row remains for has ended. A full record refuses
        // a new entry; it never drops one whose window is still set aside.
        setAside = setAside.filter { cachedWindows[$0.key] != nil }
        guard setAside.count < Self.setAsideCapacity else { return false }
        markAuditActivity()
        setAside[windowId] = SetAside(pid: pid, reason: reason, since: DispatchTime.now().uptimeNanoseconds)
        row["eligible"] = .bool(false); row["managed"] = .bool(false); row["set_aside"] = .string(reason)
        cachedWindows[windowId] = row
        if focusId == windowId { focusId = nil }
        return true
    }

    /// Only retry on deliberate activation after a cooldown. The caller
    /// must follow with a fresh full read, never reuse a prior frame target.
    @discardableResult
    func retryActivated(pid: pid_t, now: UInt64) -> Bool {
        let ids = setAside.compactMap { id, record -> Int64? in
            guard record.pid == pid, now >= record.since, now - record.since >= 30_000_000_000,
                  cachedWindows[id]?["pid"] == .int(Int64(pid)),
                  cachedWindows[id]?["set_aside"] == .string(record.reason) else { return nil }
            return id
        }
        guard !ids.isEmpty else { return false }
        markAuditActivity()
        for id in ids { setAside.removeValue(forKey: id) }
        return true
    }

    /// Observation lane. An operator start tries every window again.
    func clearSetAside() {
        guard !setAside.isEmpty || !unreadable.aside.isEmpty else { unreadable.clear(); return }
        markAuditActivity()
        setAside.removeAll()
        unreadable.clear()
    }

    /// Windows a full read is finishing without, in window-ID order.
    var unreadableWindowIds: [Int64] { unreadable.aside.keys.sorted() }

    var setAsideWindowIds: [Int64] { setAside.keys.sorted() }

    /// Resolves an already observed member without enumeration. Failure revokes
    /// authorization: no stale AX wrapper, recycled ID, or old context is used.
    var windowGenerations: [String: UInt64] {
        Dictionary(uniqueKeysWithValues: cachedWindows.keys.compactMap { id in
            windowLifetimes[id].map { (String(id), $0.generation) }
        })
    }

    func resolveWindow(windowId: Int64, observerGeneration: UInt64, expectedWindowGeneration: UInt64? = nil)
        -> Result<ProjectionWindowHandle, ProjectionObservationFailure> {
        markAuditActivity()
        let session = sessionGeneration()
        guard sessionAvailable() else {
            sessionUnavailable()
            return .failure(.init(code: "session_locked"))
        }
        guard trusted() else {
            let failure = ProjectionObservationFailure(code: "ax_untrusted")
            revokeWorldObservation(failure, generation: observerGeneration)
            return .failure(failure)
        }
        guard observerGeneration == self.observerGeneration else {
            return .failure(.init(code: "window_resolver_generation_mismatch"))
        }
        if let expectedWindowGeneration, windowLifetimes[windowId]?.generation != expectedWindowGeneration {
            return .failure(.init(code: "window_resolver_lifetime_generation_mismatch"))
        }
        guard worldComplete, worldObservationActive, coveredWindowIds.contains(windowId), let handle = handles[windowId],
              let record = cachedWindows[windowId], record["eligible"]?.boolValue == true,
              record["space_visible"]?.boolValue == true,
              let key = record["space_key"]?.stringValue, spaceEnabled(key) else {
            return .failure(.init(code: "window_resolver_authority_unavailable"))
        }
        guard AXUIElementSetMessagingTimeout(handle.element, Self.axReadTimeoutSeconds) == .success else {
            return .failure(.init(code: "ax_timeout_configuration_failed"))
        }
        let identityFailure: ProjectionObservationFailure?
        switch identityProof(handle) {
        case .success(true): identityFailure = nil
        case .success(false): identityFailure = .init(code: "window_resolver_identity_changed")
        case .failure(let failure): identityFailure = failure
        }
        if let identityFailure { return .failure(failWindow(windowId, identityFailure)) }
        if let locked = sessionFence(session) { return .failure(locked) }
        switch spaces.context(windowId: windowId) {
        case .failure(let failure):
            return .failure(failWindow(windowId, failure))
        case .success(let context):
            guard context.key == key, context.displayId == record["display_id"]?.stringValue,
                  context.visible, spaceEnabled(context.key) else {
                return .failure(failWindow(windowId, .init(code: "window_resolver_space_changed")))
            }
        }
        if let locked = sessionFence(session) { return .failure(locked) }
        return .success(handle)
    }

    #if LEYLINE_BUILD_TESTS
    /// Developer checks read an observation without its handle; production
    /// effects go through `readWindowWithHandle` so the setter handle and the
    /// read pass one admission gate.
    func readWindow(windowId: Int64, observerGeneration: UInt64, expectedWindowGeneration: UInt64? = nil)
        -> Result<TargetedWindowObservation, ProjectionObservationFailure> {
        readWindowWithHandle(windowId: windowId, observerGeneration: observerGeneration,
                             expectedWindowGeneration: expectedWindowGeneration).map(\.observation)
    }
    #endif

    /// Canonical read/handle pairing. A caller that needs a setter handle must not resolve again
    /// around this read: the returned handle passed the same lifetime/session/Space admission gate.
    func readWindowWithHandle(windowId: Int64, observerGeneration: UInt64, expectedWindowGeneration: UInt64? = nil)
        -> Result<ProjectionWindowReadback, ProjectionObservationFailure> {
        let session = sessionGeneration()
        switch resolveWindow(windowId: windowId, observerGeneration: observerGeneration,
                             expectedWindowGeneration: expectedWindowGeneration) {
        case .failure(let failure): return .failure(failure)
        case .success(let handle):
            targetedReads += 1
            let result = reader.read(element: handle.element, pid: handle.pid, expectedWindowId: windowId)
            if let locked = sessionFence(session) { return .failure(locked) }
            switch result {
            case .failure(let failure):
                return .failure(failWindow(windowId, failure))
            case .success(let window):
                guard window.windowId == windowId, window.pid == handle.pid else {
                    return .failure(failWindow(windowId, .init(code: "ax_notification_identity_mismatch")))
                }
                let request = ProjectionSnapshotRequest(reason: "effect_readback", application: nil,
                    observerGeneration: observerGeneration, accessibilityEvent: nil)
                switch windowObject(window, request: request, appName: cachedWindows[windowId]?["app"]?.stringValue ?? "") {
                case .success(let object): cachedWindows[windowId] = object
                case .failure(let failure):
                    return .failure(failWindow(windowId, failure))
                }
                return .success(.init(handle: handle, observation: window, observerGeneration: observerGeneration,
                                      completedUptimeNs: DispatchTime.now().uptimeNanoseconds))
            }
        }
    }

    /// A once-per-effect repair preserves its concrete lifecycle source and lifetime. This method
    /// never rebuilds the world or replaces an unequal AX element using only matching PID/CG IDs.
    func refreshEffectWindow(windowId: Int64, observerGeneration: UInt64, expectedWindowGeneration: UInt64)
        -> Result<ProjectionWindowHandle, ProjectionObservationFailure> {
        let session = sessionGeneration()
        let retained: ProjectionWindowHandle
        switch resolveWindow(windowId: windowId, observerGeneration: observerGeneration,
                             expectedWindowGeneration: expectedWindowGeneration) {
        case .failure(let failure): return .failure(failure)
        case .success(let handle): retained = handle
        }
        guard expectedWindowGeneration > 0, let prior = cachedWindows[windowId] else {
            return .failure(.init(code: "effect_refresh_lifetime_unavailable"))
        }
        effectHandleRefreshes += 1
        let fresh: ProjectionWindowHandle
        switch reader.freshWindowHandle(pid: retained.pid, windowId: windowId) {
        case .failure(let failure): return .failure(failure)
        case .success(let handle): fresh = handle
        }
        guard fresh.pid == retained.pid, fresh.windowId == windowId,
              elementsMatch(retained.element, fresh.element) else {
            return .failure(.init(code: "effect_refresh_registered_identity_changed"))
        }
        switch identityProof(fresh) {
        case .failure(let failure): return .failure(failure)
        case .success(false): return .failure(.init(code: "effect_refresh_fresh_identity_changed"))
        case .success(true): break
        }
        targetedReads += 1
        let observed: TargetedWindowObservation
        switch reader.read(element: fresh.element, pid: fresh.pid, expectedWindowId: windowId) {
        case .failure(let failure): return .failure(failure)
        case .success(let window): observed = window
        }
        if let locked = sessionFence(session) { return .failure(locked) }
        guard observed.windowId == windowId, observed.pid == retained.pid else {
            return .failure(.init(code: "effect_refresh_read_identity_changed"))
        }
        switch resolveWindow(windowId: windowId, observerGeneration: observerGeneration,
                             expectedWindowGeneration: expectedWindowGeneration) {
        case .failure(let failure): return .failure(failure)
        case .success(let current):
            guard elementsMatch(current.element, retained.element) else {
                return .failure(.init(code: "effect_refresh_retained_identity_changed"))
            }
        }
        let request = ProjectionSnapshotRequest(reason: "effect_handle_refresh", application: nil,
            observerGeneration: observerGeneration, accessibilityEvent: nil)
        let object: JSONObject
        switch windowObject(observed, request: request, appName: prior["app"]?.stringValue ?? "") {
        case .failure(let failure): return .failure(failure)
        case .success(let value): object = value
        }
        guard trusted(), sessionAvailable(), sessionGeneration() == session,
              self.observerGeneration == observerGeneration,
              windowLifetimes[windowId]?.generation == expectedWindowGeneration,
              object["eligible"]?.boolValue == true, object["space_visible"]?.boolValue == true,
              object["space_enabled"]?.boolValue == true,
              object["space_key"] == prior["space_key"], object["display_id"] == prior["display_id"] else {
            return .failure(.init(code: "effect_refresh_context_changed"))
        }
        handles[windowId] = fresh; cachedWindows[windowId] = object
        return .success(fresh)
    }

    func stop() {
        markAuditActivity()
        revokeWorldObservation(.init(code: "world_observation_stopped"), generation: observerGeneration)
    }

    /// The observation lane retires every pre-lock lifetime even when unlock
    /// arrived before this queued revocation ran. Usable-frame configuration is
    /// retained; the next recovery obtains a new window/Space/display baseline.
    func sessionUnavailable() {
        markAuditActivity()
        revokeWorldObservation(.init(code: "session_locked"), generation: observerGeneration)
        cachedTopology.removeAll()
        latestTargetObservation = [:]
        count = 0
    }

    /// AppKit owns usable insets. The main-thread adapter supplies fresh CG
    /// coordinates on bootstrap/display changes; absence remains unavailable.
    func setUsableDisplayFrames(_ frames: [String: Frame]) {
        markAuditActivity()
        usableDisplayFrames = frames
        guard sessionAvailable() else { sessionUnavailable(); return }
        cachedTopology = captureDisplayTopology()
        if cachedTopology.isEmpty {
            revokeWorldObservation(.init(code: "world_display_topology_unavailable"), generation: observerGeneration)
        }
    }

    func capture(_ request: ProjectionSnapshotRequest) -> ProjectionWorldSnapshot {
        markAuditActivity()
        let started = DispatchTime.now().uptimeNanoseconds
        let session = sessionGeneration()
        latestTargetObservation = [:]
        updateWorldFeedGeneration(request.observerGeneration)
        var error: ProjectionObservationFailure?
        let isSweep = WorldEvent.sweep.contains(request.reason)
        var refreshedWorld = isSweep
        var activationRecovery = false
        if !sessionAvailable() {
            sessionUnavailable()
            error = worldFailure
        } else if !trusted() {
            revokeWorldObservation(.init(code: "ax_untrusted"), generation: request.observerGeneration)
            error = worldFailure
        } else {
            if isSweep {
                rebaselineWorld(request)
            } else if let terminated = request.lifecyclePid {
                cachedWindows = cachedWindows.filter { $0.value["pid"]?.intValue != Int64(terminated) }
                handles = handles.filter { $0.value.pid != terminated }
                ownerPids.remove(terminated)
                windowLifetimes = windowLifetimes.filter { $0.value.pid != terminated }
                setAside = setAside.filter { $0.value.pid != terminated }
                unreadable.ownerTerminated(terminated)
                refreshedWorld = true
                refreshWorld(request)
            } else if observerGeneration != request.observerGeneration, !handles.isEmpty || !ownerPids.isEmpty {
                rebindWorldObserver(generation: request.observerGeneration)
            }
            #if LEYLINE_BUILD_TESTS
            // Developer checks republish cached state to read counters; it supplies no receipt or read.
            let republishOnly = request.reason == "telemetry"
            #else
            let republishOnly = false
            #endif
            if request.reason == "app_activated", !worldComplete {
                // An activation is independent lifecycle evidence, not an AX
                // retry. Replace a partial cache with one complete observation;
                // every unvalidated prior handle keeps its retired lifetime.
                latestTargetObservation["world_recovery_reason"] = worldFailure.map { .string($0.code) } ?? .null
                activationRecovery = true
                refreshedWorld = true
                rebaselineWorld(request)
            }
            observerGeneration = request.observerGeneration
            if !worldObservationActive || (refreshedWorld && !worldComplete) {
                // A focused read cannot certify a failed inventory or restore
                // lifetime authority after its lifecycle source was stopped.
                error = worldFailure
            } else if let event = request.accessibilityEvent, isolatedOwners[event.pid] != nil {
                // A focus callback cannot restore lost lifecycle coverage.
                if !event.isWorldObservation { focusId = nil }
            } else if let event = request.accessibilityEvent {
                latestTargetObservation = [
                    "source_observer_generation": (event.sourceObserverGeneration
                        ?? (event.isWorldObservation ? nil : event.generation)).map { .int(Int64(clamping: $0)) } ?? .null,
                    "admission_observer_generation": .int(Int64(clamping: request.observerGeneration)),
                    "source_receipt_uptime_ns": .int(Int64(clamping: event.receiptUptimeNs)),
                ]
                if let sourceGeneration = event.sourceObserverGeneration,
                   sourceGeneration != worldObserverGeneration || !worldObservationActive {
                    error = .init(code: "world_notification_source_generation_mismatch")
                } else if event.kind == .worldObserverDegraded {
                    revokeWorldObservation(.init(code: event.degradedReason ?? "ax_world_observer_degraded"),
                                           generation: request.observerGeneration)
                    error = worldFailure
                } else if event.kind == .focusedWindowDestroyed || event.kind == .focusedWindowMinimized {
                    if let id = event.windowId {
                        // A late destroyed/minimized callback must identify the
                        // retained concrete window, rather than only a reused ID.
                        if let prior = handles[id],
                           (prior.pid != event.pid || event.element == nil
                            || !elementsMatch(prior.element, event.element!)) {
                            error = .init(code: "lifecycle_notification_identity_mismatch")
                        } else if event.kind == .focusedWindowDestroyed {
                            retireWindow(id)
                            setAside.removeValue(forKey: id)
                            unreadable.forget(id)
                            unreadThisSweep.remove(id)
                            sampledWindowIds?.remove(id)
                        } else if var record = cachedWindows[id] {
                            sampledWindowIds?.remove(id)
                            record["minimized"] = .bool(true)
                            record["eligible"] = .bool(false)
                            record["managed"] = .bool(false)
                            cachedWindows[id] = record
                        }
                        if error == nil, focusId == id { focusId = nil }
                    } else {
                        worldComplete = false
                        worldFailure = .init(code: "lifecycle_notification_identity_missing")
                        focusId = nil
                        error = worldFailure
                    }
                } else if event.kind == .focusedWindowChanged, event.element == nil {
                    focusId = nil
                } else {
                    error = updateTarget(element: event.element, pid: event.pid,
                                         expectedId: event.windowId, request: request,
                                         becomesFocus: !event.isWorldObservation)
                }
            } else if republishOnly {
            } else if request.reason == "ax_observer_degraded" {
                focusId = nil
                error = .init(code: "ax_observer_degraded")
            } else if let application = request.application, isolatedOwners[application.pid] != nil {
                focusId = nil
            } else if let application = request.application {
                switch reader.focusedElement(pid: application.pid) {
                case .failure(let failure): focusId = nil; error = failure
                case .success(let element):
                    if let element {
                        error = updateTarget(element: element, pid: application.pid, expectedId: nil,
                                             request: request, becomesFocus: true)
                    } else { focusId = nil }
                }
            } else { focusId = nil }
        }
        latestTargetObservation["inventory_is_cached"] = .bool(!refreshedWorld
            && latestTargetObservation["ignored_retained_cohort_validation_performed"]?.boolValue != true)
        if !sessionAvailable() || sessionGeneration() != session {
            sessionUnavailable()
            error = worldFailure
        }
        latestTargetObservation["world_recovered"] = .bool(activationRecovery && worldComplete && error == nil)
        if error != nil { failures += 1 }
        count = Int64(cachedWindows.values.filter { $0["onscreen"]?.boolValue == true && $0["minimized"]?.boolValue != true }.count)
        let focus = error == nil && worldComplete
            ? focusId.flatMap { cachedWindows[$0] }.map(JSONValue.object) ?? .null : .null
        return snapshot(request, focus: focus, error: error, started: started, session: session)
    }

    /// One activity-triggered check. Compare like-for-like CG membership,
    /// including attached and ignored rows. AX callbacks already applied to
    /// the cache update the expected set; a discrepancy only asks for a sweep.
    func windowListChanged() -> Bool {
        guard sessionAvailable(), trusted(), worldComplete, worldObservationActive,
              let expected = sampledWindowIds, let current = reader.visibleDesktopWindowIds(),
              sessionAvailable(), trusted() else { return false }
        return expected != current
    }

    /// The window server reports a window joining or leaving a Space, including a
    /// Mission Control move that raises no AX or workspace event. A cached window
    /// now on another Space owes a sweep; one on no Space was destroyed, which the
    /// AX lifecycle reports. While the world is incomplete, only a window the last
    /// read could not classify owes one.
    func windowChangedSpace(windowId: Int64) -> Bool {
        guard sessionAvailable(), trusted() else { return false }
        // A visible window the last read could not classify has no AX lifetime to
        // end it. Its own join/leave notification is the one event that can.
        if !worldComplete { return worldFailure?.unresolvedWindowIds.contains(windowId) == true }
        // A window the read is finishing without has no AX lifetime either. Leaving
        // every Space is how it closes, and the sweep ends its record.
        if unreadable.aside[windowId] != nil { return !spaces.occupiesSpace(windowId: windowId) }
        guard worldObservationActive,
              let row = cachedWindows[windowId], row["space_identity_available"]?.boolValue == true else { return false }
        switch spaces.context(windowId: windowId) {
        case .success(let context):
            return context.key != row["space_key"]?.stringValue || context.visible != row["space_visible"]?.boolValue
        case .failure:
            return spaces.occupiesSpace(windowId: windowId)
        }
    }

    /// A read that has just decided to leave a window out reads once more at once,
    /// now without it, so the world completes in the same capture.
    private func refreshWorld(_ request: ProjectionSnapshotRequest) {
        if readWorld(request) { _ = readWorld(request) }
    }

    /// One full read. True when it failed and, on that evidence, a window is newly
    /// left out of the next read (`ProjectionUnreadableWindows`).
    private func readWorld(_ request: ProjectionSnapshotRequest) -> Bool {
        guard sessionAvailable() else { sessionUnavailable(); return false }
        let tolerated = unreadable.tolerated
        isolatedOwners.removeAll()
        isolatedDisplays.removeAll()
        sampledWindowIds = nil
        unreadThisSweep.removeAll()
        var blamed: [Int64: ProjectionUnreadableWindows.Entry] = [:]
        var skipped: Set<Int64> = []
        var unlisted: Set<Int64> = []
        worldComplete = false
        worldFailure = nil
        let priorHandles = handles
        let priorSourceGeneration = worldObservationActive ? worldObserverGeneration : nil
        cachedWindows.removeAll()
        handles.removeAll()
        observerGeneration = request.observerGeneration
        fullEnumerations += 1
        switch reader.inventory(enrollOwners: { [self] owners in
            guard sessionAvailable() else { return .failure(.init(code: "session_locked")) }
            guard let worldObserver else { return .failure(.init(code: "world_lifecycle_observer_unavailable")) }
            if worldObservationActive, owners == observedOwnerPids {
                return worldObserver.retryOwners(generation: worldObserverGeneration)
            }
            revokeWorldObservation(.init(code: "world_observation_membership_changed"), generation: request.observerGeneration)
            worldFailure = nil
            worldEventLock.lock()
            worldObserverGeneration &+= 1
            worldObservationActive = true
            worldEventLock.unlock()
            let result = worldObserver.begin(ownerPids: owners, generation: worldObserverGeneration)
            if case .success = result { observedOwnerPids = owners }
            return result
        }, tolerating: tolerated) {
        case .failure(let failure):
            revokeWorldObservation(failure, generation: request.observerGeneration)
            // Only a visible window AX did not list is named here, with its owner.
            let reason = String(failure.code.prefix { $0 != ":" })
            return unreadable.failed(failure.unresolvedOwners.mapValues { .init(pid: $0.pid, app: $0.name, reason: reason) },
                                     now: DispatchTime.now().uptimeNanoseconds)
        case .success(let inventory):
            sampledWindowIds = inventory.sampledOwners.map { Set($0.keys) }
            isolatedOwners = inventory.unavailableOwners.merging(worldObserver?.unavailableOwners ?? [:]) { first, _ in first }
            unlisted = Set(inventory.unreadWindows.keys)
            for (id, owner) in inventory.unreadWindows where unreadable.aside[id]?.pid != owner.pid {
                if unreadable.aside[id] != nil { unreadable.forget(id) }
                guard id > 0, owner.pid > 0, inventory.sampledOwners?[id] == owner.pid else {
                    revokeWorldObservation(.init(code: "unreadable_window_owner_changed", unresolvedWindowIds: [id]),
                                           generation: request.observerGeneration)
                    return false
                }
                blamed[id] = .init(pid: owner.pid, app: owner.name, reason: "world_visible_window_set_incomplete")
            }
            let presentIds = Set(inventory.handles.map(\.windowId))
            // A recovery survivor needs an actual retained handle and uninterrupted
            // lifecycle coverage. Matching PID/ID alone never preserves a token.
            windowLifetimes = windowLifetimes.filter { id, lifetime in
                let fresh = inventory.handles.filter { $0.windowId == id }
                guard priorSourceGeneration == worldObserverGeneration, worldObservationActive,
                      presentIds.contains(id), let prior = priorHandles[id],
                      prior.pid == lifetime.pid, coveredWindowIds.contains(id), fresh.count == 1,
                      fresh[0].pid == lifetime.pid, elementsMatch(fresh[0].element, prior.element) else { return false }
                return identityIsCurrent(prior)
            }
            ownerPids = inventory.ownerPids
            for handle in inventory.handles {
                guard sessionAvailable() else { sessionUnavailable(); return false }
                if isolatedOwners[handle.pid] != nil {
                    retireWindow(handle.windowId)
                    skipped.insert(handle.windowId)
                    continue
                }
                handles[handle.windowId] = handle
                targetedReads += 1
                let read = reader.read(element: handle.element, pid: handle.pid, expectedWindowId: handle.windowId)
                guard sessionAvailable() else { sessionUnavailable(); return false }
                switch read {
                case .failure(let failure):
                    retireWindow(handle.windowId)
                    // A listed window whose read keeps failing is the same case as an
                    // unlisted one: once left out, its failure no longer fails the read.
                    if tolerated.contains(handle.windowId), unreadable.aside[handle.windowId]?.pid == handle.pid {
                        skipped.insert(handle.windowId)
                        continue
                    }
                    if unreadable.aside[handle.windowId] != nil { unreadable.forget(handle.windowId) }
                    blamed[handle.windowId] = .init(pid: handle.pid, app: inventory.ownerNames[handle.pid] ?? "",
                        reason: String(failure.code.prefix { $0 != ":" }))
                    if inventory.sampledOwners?[handle.windowId] == handle.pid, handle.pid > 0 {
                        skipped.insert(handle.windowId)
                    } else { worldFailure = worldFailure ?? failure }
                case .success(let window):
                    guard window.windowId == handle.windowId, window.pid == handle.pid else {
                        retireWindow(handle.windowId)
                        worldFailure = worldFailure ?? .init(code: "ax_inventory_identity_changed_during_read")
                        continue
                    }
                    switch windowObject(window, request: request, appName: "") {
                    case .failure(let failure):
                        retireWindow(handle.windowId)
                        if let display = failure.unavailableDisplay, !display.isEmpty {
                            isolatedDisplays[display] = failure.code
                            skipped.insert(handle.windowId)
                            continue
                        }
                        worldFailure = worldFailure ?? failure
                    case .success(let object): cachedWindows[window.windowId] = object
                    }
                }
            }
            let unresolved = inventory.visibleWindowIds.subtracting(Set(cachedWindows.keys)).subtracting(skipped)
            guard unresolved.isEmpty else {
                worldFailure = worldFailure ?? .init(code: "world_visible_window_set_incomplete", unresolvedWindowIds: unresolved)
                return unreadable.failed(blamed, now: DispatchTime.now().uptimeNanoseconds)
            }
            rebindWorldObserver(generation: request.observerGeneration)
        }
        cachedTopology = captureDisplayTopology()
        if cachedTopology.isEmpty {
            revokeWorldObservation(.init(code: "world_display_topology_unavailable"), generation: request.observerGeneration)
        }
        guard worldComplete else { return unreadable.failed(blamed, now: DispatchTime.now().uptimeNanoseconds) }
        // What this read still could not read stays left out. Anything else tracked
        // ends only when it is on no Space: absence from the visible set is not that.
        let unread = unlisted.union(skipped)
        _ = unreadable.failed(blamed, now: DispatchTime.now().uptimeNanoseconds)
        unreadThisSweep = unread.intersection(unreadable.tolerated).union(blamed.keys)
        unreadable.completed(gone: unreadable.tracked.subtracting(unread).filter { !spaces.occupiesSpace(windowId: $0) })
        unreadable.trim(live: Set(cachedWindows.keys).union(handles.keys))
        return false
    }

    private func rebaselineWorld(_ request: ProjectionSnapshotRequest) {
        guard sessionAvailable() else { sessionUnavailable(); return }
        spaceBaselines += 1
        switch spaces.rebaseline() {
        case .failure(let failure): revokeWorldObservation(failure, generation: request.observerGeneration)
        case .success: refreshWorld(request)
        }
    }

    private func rebindWorldObserver(generation: UInt64) {
        guard sessionAvailable() else { sessionUnavailable(); return }
        guard let worldObserver else {
            revokeWorldObservation(.init(code: "world_lifecycle_observer_unavailable"), generation: generation)
            return
        }
        if !worldObservationActive || ownerPids != observedOwnerPids {
            revokeWorldObservation(.init(code: "world_lifecycle_observer_authority_unavailable"), generation: generation)
            return
        }
        // Owner changes force the observer implementation to replace concrete
        // sources, ending continuity for every prior lifetime.
        let invalid = handles.keys.sorted().filter { id in handles[id].map { !identityIsCurrent($0) } ?? true }
        let onlyIgnored = !invalid.isEmpty && invalid.allSatisfy { id in
            guard let row = cachedWindows[id] else { return false }
            return row["eligible"]?.boolValue == false && row["managed"]?.boolValue == false
                && row["role"]?.stringValue == "AXWindow"
                && ["AXDialog", "AXSystemDialog", "AXHelpTag"].contains(row["subrole"]?.stringValue ?? "")
        }
        if invalid.contains(where: { id in
            guard let row = cachedWindows[id], row["role"]?.stringValue == "AXWindow" else { return true }
            return !["AXStandardWindow", "AXDialog", "AXSystemDialog", "AXHelpTag"].contains(row["subrole"]?.stringValue ?? "")
        }) {
            revokeWorldObservation(.init(code: "ax_retained_unclassified_identity_unavailable"), generation: generation)
            return
        }
        if onlyIgnored {
            switch validateIgnoredRetirement(Set(invalid), generation: generation) {
            case .success:
                latestTargetObservation["ignored_retained_window_ids"] = .array(invalid.map(JSONValue.int))
                for id in invalid { retireWindow(id) }
            case .failure(let failure):
                latestTargetObservation["ignored_retained_validation_failure"] = .string(failure.code)
                revokeWorldObservation(failure, generation: generation)
                return
            }
        }
        var retiredIdentities: [JSONValue] = []
        for id in onlyIgnored ? [] : invalid {
            guard let prior = handles[id], let lifetime = windowLifetimes[id] else { continue }
            retiredIdentities.append(.object(["window_id": .int(id), "pid": .int(Int64(prior.pid)),
                "window_generation": .int(Int64(clamping: lifetime.generation))]))
            retireWindow(id)
            worldFailure = worldFailure ?? .init(code: "ax_retained_window_identity_unavailable:id=\(id),pid=\(prior.pid)")
        }
        if !retiredIdentities.isEmpty {
            latestTargetObservation["retired_window_identities"] = .array(retiredIdentities)
        }
        let inventory = ProjectionWindowInventory(handles: Array(handles.values),
            visibleWindowIds: Set(cachedWindows.values.filter { $0["onscreen"]?.boolValue == true }.compactMap { $0["window_id"]?.intValue }),
            ownerPids: ownerPids)
        switch worldObserver.replace(inventory: inventory, generation: worldObserverGeneration) {
        case .failure(let failure): revokeWorldObservation(failure, generation: generation)
        case .success:
            isolatedOwners.merge(worldObserver.unavailableOwners) { first, _ in first }
            if !isolatedOwners.isEmpty {
                let lost = handles.values.filter { isolatedOwners[$0.pid] != nil }.map(\.windowId)
                for id in lost { retireWindow(id) }
            }
            coveredWindowIds = Set(handles.keys)
            worldComplete = worldFailure == nil
        }
        for id in cachedWindows.keys {
            cachedWindows[id]?["observer_generation"] = .int(Int64(clamping: generation))
        }
        observerGeneration = generation
    }

    /// A dead positively ignored AX row may disappear without ending managed
    /// authority. Prove the current live cohort first; never infer identity from
    /// frame/z-order, refresh a managed wrapper, or carry a token through failure.
    private func validateIgnoredRetirement(_ retired: Set<Int64>, generation: UInt64) -> Result<Void, ProjectionObservationFailure> {
        let source = worldObserverGeneration, session = sessionGeneration(), started = DispatchTime.now().uptimeNanoseconds
        let topology = cachedTopology, usable = usableDisplayFrames
        let guardRead: ProjectionAuditGuard = { [self] in
            guard sessionAvailable(), sessionGeneration() == session, trusted(), worldObservationActive, worldObserverGeneration == source,
                  worldFeedGeneration == generation, cachedTopology == topology, usableDisplayFrames == usable,
                  worldComplete, worldFailure == nil else { return .init(code: "ignored_retained_authority_unavailable") }
            return projectionAXReadBudgetAllowsCall(started: started, now: DispatchTime.now().uptimeNanoseconds)
                ? nil : .init(code: "ignored_retained_validation_deadline")
        }
        fullEnumerations += 1
        latestTargetObservation["inventory_is_cached"] = .bool(false)
        latestTargetObservation["ignored_retained_cohort_validation_performed"] = .bool(true)
        let ignored = retired.compactMap { handles[$0] }
        let inventory: ProjectionWindowInventory
        let unread = unreadable.tolerated.union(unreadThisSweep)
        switch reader.auditInventory(ignored: ignored, tolerating: unread, beforeExternalCall: guardRead) {
        case .failure(let failure): return .failure(failure)
        case .success(let value): inventory = value
        }
        guard inventory.ownerPids == ownerPids, ownerPids == observedOwnerPids, retired.isDisjoint(with: inventory.visibleWindowIds),
              Set(inventory.unavailableOwners.keys).isSubset(of: isolatedOwners.keys),
              Set(inventory.handles.map(\.windowId)).count == inventory.handles.count,
              inventory.handles.allSatisfy({ $0.windowId > 0 && $0.pid > 0 && !retired.contains($0.windowId) }) else {
            return .failure(.init(code: "ignored_retained_inventory_owner_or_alias_changed"))
        }
        displayEnumerations += 1
        switch displayTopologyReader(usable, guardRead) {
        case .failure(let failure): return .failure(failure)
        case .success(let current):
            guard current == topology else { return .failure(.init(code: "ignored_retained_display_topology_changed")) }
        }
        let expected = Set(cachedWindows.filter { _, row in row["eligible"]?.boolValue == true
            && row["onscreen"]?.boolValue == true && row["space_visible"]?.boolValue == true }.keys)
        var actual: Set<Int64> = []
        var newIgnored: [(ProjectionWindowHandle, TargetedWindowObservation)] = []
        for fresh in inventory.handles where !unread.contains(fresh.windowId) && isolatedOwners[fresh.pid] == nil {
            if let failure = guardRead() { return .failure(failure) }
            let window: TargetedWindowObservation
            targetedReads += 1
            switch reader.auditRead(handle: fresh, beforeExternalCall: guardRead) {
            case .failure(let failure): return .failure(failure)
            case .success(let value): window = value
            }
            guard window.windowId == fresh.windowId, window.pid == fresh.pid else {
                return .failure(.init(code: "ignored_retained_inventory_identity_changed"))
            }
            let knownIgnored = window.role == "AXWindow" && ["AXDialog", "AXSystemDialog", "AXHelpTag"].contains(window.subrole)
            guard window.role == "AXWindow", window.subrole == "AXStandardWindow" || knownIgnored else {
                return .failure(.init(code: "ignored_retained_inventory_classification_unknown"))
            }
            if let prior = handles[window.windowId] {
                if let failure = guardRead() { return .failure(failure) }
                guard prior.pid == fresh.pid, elementsMatch(prior.element, fresh.element), identityIsCurrent(prior) else {
                    return .failure(.init(code: "ignored_retained_inventory_alias_or_pid_changed"))
                }
            } else {
                guard knownIgnored, cachedWindows[window.windowId] == nil else {
                    return .failure(.init(code: "ignored_retained_inventory_new_managed_identity"))
                }
                newIgnored.append((fresh, window))
            }
            let facts = windowFacts(window, appName: cachedWindows[window.windowId]?["app"]?.stringValue ?? "")
            guard Self.eligible(window, facts: facts, setAside: setAsideReason(windowId: window.windowId, pid: window.pid)) else { continue }
            let context: ProjectionSpaceContext
            if let failure = guardRead() { return .failure(failure) }
            switch spaces.context(windowId: window.windowId) {
            case .failure(let failure): return .failure(failure)
            case .success(let value): context = value
            }
            if let failure = guardRead() { return .failure(failure) }
            guard context.visible else { continue }
            actual.insert(window.windowId)
            guard expected.contains(window.windowId), inventory.visibleWindowIds.contains(window.windowId),
                  let prior = handles[window.windowId], let lifetime = windowLifetimes[window.windowId],
                  let row = cachedWindows[window.windowId], coveredWindowIds.contains(window.windowId),
                  prior.pid == fresh.pid, lifetime.pid == fresh.pid, elementsMatch(prior.element, fresh.element),
                  row["pid"]?.intValue == Int64(window.pid), row["window_generation"]?.intValue == Int64(clamping: lifetime.generation),
                  row["space_key"]?.stringValue == context.key, row["display_id"]?.stringValue == context.displayId,
                  row["space_enabled"]?.boolValue == spaceEnabled(context.key) else {
                return .failure(.init(code: "ignored_retained_managed_identity_or_scope_changed"))
            }
        }
        guard actual == expected, guardRead() == nil else {
            return .failure(.init(code: "ignored_retained_managed_cohort_incomplete"))
        }
        let request = ProjectionSnapshotRequest(reason: "app_activated", application: nil, observerGeneration: generation, accessibilityEvent: nil)
        for (handle, window) in newIgnored {
            if let failure = guardRead() { return .failure(failure) }
            switch windowObject(window, request: request, appName: "") {
            case .failure(let failure): return .failure(failure)
            case .success(let row): handles[handle.windowId] = handle; cachedWindows[handle.windowId] = row
            }
        }
        if let failure = guardRead() { return .failure(failure) }
        return .success(())
    }

    private func updateTarget(element: AXUIElement?, pid: pid_t, expectedId: Int64?,
                              request: ProjectionSnapshotRequest, becomesFocus: Bool) -> ProjectionObservationFailure? {
        guard sessionAvailable() else { sessionUnavailable(); return worldFailure }
        targetedReads += 1
        let read = reader.read(element: element, pid: pid, expectedWindowId: expectedId)
        guard sessionAvailable() else { sessionUnavailable(); return worldFailure }
        switch read {
        case .failure(let failure):
            // A window the full read is finishing without stays unreadable when it
            // is the focused one. It has no row to retire and holds no focus.
            if let id = expectedId ?? element.flatMap({ reader.windowId(of: $0) }),
               unreadable.aside[id] != nil || unreadThisSweep.contains(id) {
                if becomesFocus { focusId = nil }
                return nil
            }
            if let expectedId { retireWindow(expectedId) }
            worldComplete = false
            worldFailure = failure
            if becomesFocus || focusId == expectedId { focusId = nil }
            return failure
        case .success(let window):
            guard window.pid == pid, expectedId == nil || expectedId == window.windowId else {
                if let expectedId { retireWindow(expectedId) }
                worldComplete = false
                worldFailure = .init(code: "ax_notification_identity_mismatch")
                focusId = nil
                return worldFailure
            }
            // A window a full read reported unlisted is admitted only by a full read
            // that lists it, or by its own creation event. A focus read that happens
            // to reach it builds no row: that row could never be resolved, and it
            // would mark the window as one that may hold a tile.
            if handles[window.windowId] == nil,
               !(request.accessibilityEvent?.isWorldObservation == true && request.accessibilityEvent?.kind == .windowCreated),
               unreadThisSweep.contains(window.windowId) || unreadable.tracks(window.windowId)
                    || worldFailure?.unresolvedWindowIds.contains(window.windowId) == true {
                if becomesFocus { focusId = nil }
                return nil
            }
            var retainedCanonical: ProjectionWindowHandle?
            if let prior = handles[window.windowId] {
                if request.accessibilityEvent?.isWorldObservation == true,
                   request.accessibilityEvent?.kind != .windowCreated,
                   (prior.pid != pid || element == nil || !elementsMatch(prior.element, element!)) {
                    return .init(code: "ax_notification_retained_handle_mismatch")
                }
                if !worldObservationActive || !coveredWindowIds.contains(window.windowId)
                    || prior.pid != pid || !identityIsCurrent(prior) {
                    windowLifetimes.removeValue(forKey: window.windowId)
                } else if request.accessibilityEvent?.kind != .windowCreated,
                          windowLifetimes[window.windowId]?.pid == pid,
                          let element, elementsMatch(prior.element, element) {
                    // A registered callback may carry the pre-repair equivalent wrapper. Its
                    // immutable capsule remains read evidence; the refreshed setter wrapper wins.
                    retainedCanonical = prior
                }
            } else { windowLifetimes.removeValue(forKey: window.windowId) }
            if let retainedCanonical { handles[window.windowId] = retainedCanonical }
            else if let element { handles[window.windowId] = .init(element: element, pid: pid, windowId: window.windowId) }
            switch windowObject(window, request: request, appName: request.application?.pid == pid ? request.application?.name ?? "" : "") {
            case .failure(let failure):
                retireWindow(window.windowId)
                if let display = failure.unavailableDisplay, isolatedDisplays[display] != nil {
                    if becomesFocus { focusId = nil }
                    return nil
                }
                worldComplete = false
                worldFailure = failure
                if becomesFocus || focusId == window.windowId { focusId = nil }
                return failure
            case .success(let object):
                cachedWindows[window.windowId] = object
                unreadThisSweep.remove(window.windowId)
                if let event = request.accessibilityEvent {
                    if window.onscreen && !window.minimized { sampledWindowIds?.insert(window.windowId) }
                    else { sampledWindowIds?.remove(window.windowId) }
                    if event.isWorldObservation, event.kind == .windowCreated {
                        coveredWindowIds.insert(window.windowId)
                    }
                    latestTargetObservation.merge([
                        "target_window_id": .int(window.windowId), "target_pid": .int(Int64(window.pid)),
                        "target_receipt_uptime_ns": .int(Int64(clamping: event.receiptUptimeNs)),
                        "target_read_completed_uptime_ns": object["observed_uptime_ns"] ?? .null,
                        "target_read_performed": .bool(true), "target_kind": .string(event.kind.rawValue),
                        "target_registration_generation": .int(Int64(clamping: event.windowGeneration)),
                        "target_source_observer_generation": object["source_observer_generation"] ?? .null,
                        "target_window_generation": object["window_generation"] ?? .null,
                    ], uniquingKeysWith: { _, new in new })
                }
                if becomesFocus { focusId = window.windowId }
                return nil
            }
        }
    }

    private func windowObject(_ window: TargetedWindowObservation, request: ProjectionSnapshotRequest,
                              appName: String) -> Result<JSONObject, ProjectionObservationFailure> {
        let isCreation = request.accessibilityEvent?.kind == .windowCreated
        if isCreation || windowLifetimes[window.windowId]?.pid != window.pid {
            nextWindowLifetime &+= 1
            windowLifetimes[window.windowId] = WindowLifetime(pid: window.pid, generation: nextWindowLifetime)
        }
        var object = windowFacts(window, appName: appName)
        object["observer_generation"] = .int(Int64(request.observerGeneration))
        object["source_observer_generation"] = .int(Int64(clamping: request.accessibilityEvent?.sourceObserverGeneration
            ?? request.accessibilityEvent?.generation ?? worldObserverGeneration))
        object["window_generation"] = .int(Int64(clamping: windowLifetimes[window.windowId]!.generation))
        object["registration_generation"] = .int(Int64(clamping: request.accessibilityEvent?.windowGeneration ?? 0))
        let aside = setAsideReason(windowId: window.windowId, pid: window.pid)
        let eligible = Self.eligible(window, facts: object, setAside: aside)
        object["eligible"] = .bool(eligible)
        object["managed"] = .bool(eligible)
        if let aside { object["set_aside"] = .string(aside) }
        switch spaces.context(windowId: window.windowId) {
        case .failure(let failure):
            if eligible { return .failure(failure) }
            object["space_identity_available"] = .bool(false)
            object["space_identity_failure"] = .string(failure.code)
        case .success(let context):
            object["space_key"] = .string(context.key)
            object["display_id"] = .string(context.displayId)
            object["space_visible"] = .bool(context.visible)
            object["space_enabled"] = .bool(spaceEnabled(context.key))
            object["space_identity_source"] = .string("window_server_space_uuid")
            object["space_identity_available"] = .bool(true)
        }
        object["observed_uptime_ns"] = .int(Int64(clamping: DispatchTime.now().uptimeNanoseconds))
        // Rows eligible for a tile need checkpoint protection on a later failed read.
        unreadable.read(window.windowId, holdsTile: eligible)
        return .success(object)
    }

    private func windowFacts(_ window: TargetedWindowObservation, appName: String) -> JSONObject {
        [
            "window_id": .int(window.windowId), "pid": .int(Int64(window.pid)),
            "app": .string(window.appName.isEmpty ? appName : window.appName), "title": .string(window.title),
            "frame": .object(["x": .double(window.frame.x), "y": .double(window.frame.y),
                              "w": .double(window.frame.w), "h": .double(window.frame.h)]),
            "role": .string(window.role), "subrole": .string(window.subrole),
            "resizable": .bool(window.resizable), "movable": .bool(window.movable),
            "minimized": .bool(window.minimized), "destroyed": .bool(false), "onscreen": .bool(window.onscreen),
        ]
    }

    private func captureDisplayTopology() -> [JSONValue] {
        guard sessionAvailable() else { return [] }
        displayEnumerations += 1
        return (try? displayTopologyReader(usableDisplayFrames, { [self] in sessionAvailable() ? nil : .init(code: "session_locked") }).get()) ?? []
    }

    private func snapshot(_ request: ProjectionSnapshotRequest, focus suppliedFocus: JSONValue,
                          error suppliedError: ProjectionObservationFailure?, started: UInt64,
                          session: UInt64) -> ProjectionWorldSnapshot {
        var focus = suppliedFocus
        var error = suppliedError
        var contexts: [JSONValue] = []
        var activeContext: JSONValue = .null
        if sessionAvailable(), sessionGeneration() == session, trusted(), case .success(let current) = spaces.currentContexts() {
            // A display showing a native full-screen Space keeps an exact context that
            // tiles nothing; the other displays plan independently of it.
            contexts = current.map { context in
                .object(["space_key": .string(context.key), "display_id": .string(context.displayId),
                         "space_kind": .string(context.desktop ? "desktop" : ResidentSpaceKind.nonDesktop),
                         "space_enabled": .bool(context.desktop && spaceEnabled(context.key)), "space_visible": .bool(context.visible),
                         "space_identity_available": .bool(true),
                         "space_identity_source": .string("window_server_space_uuid")])
            }
            if let display = focus.at(path: "display_id")?.stringValue {
                activeContext = contexts.first { $0.at(path: "display_id")?.stringValue == display } ?? .null
            } else if contexts.count == 1 { activeContext = contexts[0] }
        }
        if !sessionAvailable() || sessionGeneration() != session {
            sessionUnavailable()
            error = worldFailure
            focus = .null
            activeContext = .null
            contexts = []
        }
        // Publish one consistent desktop. A display is present in all four
        // authorizing views (geometry, Space, window rows and focus) or none.
        // Keep the unfiltered cache on this lane for lifecycle and audit reads.
        var topology = cachedTopology
        var windows = cachedWindows.keys.sorted().compactMap { cachedWindows[$0].map(JSONValue.object) }
        var excluded = isolatedDisplays
        var incomplete = worldFailure
        let contextDisplays = Set(contexts.compactMap { $0.at(path: "display_id")?.stringValue })
        let displayNames = Set(cachedTopology.compactMap { $0.at(path: "display_id")?.stringValue })
        if worldComplete, !contextDisplays.isDisjoint(with: displayNames) {
            for display in cachedTopology {
                guard let id = display.at(path: "display_id")?.stringValue else { continue }
                if display.at(path: "usable_frame_known") != .bool(true) {
                    excluded[id] = "display_usable_frame_unknown"
                } else if !contextDisplays.contains(id) {
                    excluded[id] = excluded[id] ?? "independent_current_display_space_unavailable"
                }
            }
        }
        if worldComplete, !excluded.isEmpty {
            let allowed = displayNames.intersection(contextDisplays).subtracting(excluded.keys)
            if allowed.isEmpty || !Set(excluded.keys).isSubset(of: displayNames) {
                if let display = excluded.keys.sorted().first, let cause = excluded[display] {
                    incomplete = .init(code: "\(cause):display=\(display)")
                }
            } else {
                func admitted(_ row: JSONValue) -> Bool {
                    row.at(path: "display_id")?.stringValue.map { allowed.contains($0) } ?? false
                }
                topology = topology.filter(admitted)
                contexts = contexts.filter(admitted)
                windows = windows.filter(admitted)
                if !admitted(focus) { focus = .null; activeContext = .null }
            }
        }
        if worldComplete && contexts.isEmpty { incomplete = .init(code: "independent_current_display_space_unavailable") }
        if worldComplete && !trusted() { incomplete = .init(code: "ax_untrusted") }
        let partial = !excluded.isEmpty || !isolatedOwners.isEmpty || !unreadThisSweep.isEmpty
        if worldComplete && partial {
            if focus == .null { activeContext = .null }
            // No partial capture can stand in for an observed empty layout.
            if !windows.contains(where: { $0.isLiveEnabledWindow }) {
                incomplete = incomplete ?? .init(code: "partial_observation_without_tileable_window")
            }
        }
        if incomplete != nil {
            error = error ?? incomplete
            focus = .null
            activeContext = .null
        }
        var observation: JSONObject = [
            "ready": .bool(error == nil), "failure_code": error.map { .string($0.code) } ?? .null,
            "world_complete": .bool(worldComplete && incomplete == nil), "world_failure_code": incomplete.map { .string($0.code) } ?? .null,
            "reason": .string(request.reason), "inventory_is_cached": .bool(request.reason != "world_seed"),
            "full_enumeration_count": .int(fullEnumerations), "targeted_read_count": .int(targetedReads),
            "effect_handle_refresh_count": .int(effectHandleRefreshes),
            "cache_audit_enumeration_count": .int(auditEnumerations), "cache_audit_targeted_read_count": .int(auditReads),
            "cache_audit_display_enumeration_count": .int(auditDisplays),
            "failure_count": .int(failures), "space_baseline_count": .int(spaceBaselines),
            "display_enumeration_count": .int(displayEnumerations),
            "session_generation": .int(Int64(clamping: session)),
            "read_started_uptime_ns": .int(Int64(clamping: started)),
            "read_completed_uptime_ns": .int(Int64(clamping: DispatchTime.now().uptimeNanoseconds)),
            "ax_call_timeout_ms": .int(Int64(Self.axMessageBudgetNs / 1_000_000)),
            "ax_total_read_budget_ms": .int(Int64(Self.axTotalReadBudgetNs / 1_000_000)),
            "world_source_observer_generation": worldObservationActive ? .int(Int64(clamping: worldObserverGeneration)) : .null,
            "admission_observer_generation": .int(Int64(clamping: request.observerGeneration)),
            "source_observer_generation": .null,
            "space_identity_source": .string("window_server_space_uuid"),
            "target_window_id": .null, "target_receipt_uptime_ns": .null,
            "target_read_completed_uptime_ns": .null, "target_read_performed": .bool(false), "target_kind": .null,
        ]
        observation["unreadable_windows"] = .array(unreadable.published)
        observation["unreadable_pending"] = unreadable.pending
        let missing = unreadThisSweep.sorted()
        observation["isolated_window_ids"] = .array(missing.map(JSONValue.int))
        observation["isolated_prior_tile_ids"] = .array(missing.filter(unreadable.wasRead).map(JSONValue.int))
        observation["isolated_pids"] = .array(isolatedOwners.keys.sorted().map { .int(Int64($0)) })
        observation["isolated_display_ids"] = .array(cachedTopology.compactMap { display in
            guard let id = display.at(path: "display_id")?.stringValue, excluded[id] != nil else { return nil }
            return display.at(path: "id")
        })
        let appFailures: [JSONValue] = isolatedOwners.sorted { $0.key < $1.key }.map { pid, cause in
            .object(["pid": .int(Int64(pid)), "reason": .string(cause)])
        }
        let displayFailures: [JSONValue] = excluded.sorted { $0.key < $1.key }.map { display, cause in
            .object(["display_id": .string(display), "reason": .string(cause)])
        }
        observation["isolation_failures"] = .array(appFailures + displayFailures)
        for (key, value) in latestTargetObservation { observation[key] = value }
        return ProjectionWorldSnapshot(windowsOnscreen: count, focus: focus, observation: observation,
           windows: windows, topology: topology, activeContext: activeContext, spaceContexts: contexts)
    }
}
