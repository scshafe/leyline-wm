// Window-reading vocabulary shared by the projection snapshot, its live AX
// reader and the test fakes: identities, observations, attribute batches,
// handles, inventories and the TargetedProjectionWindowReading protocol.
// Moved verbatim from TargetedProjectionSnapshot.swift.
import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import LeylineModel

/// @canonical projection_system_ui_owner -- only positively identified OS
/// composition surfaces are excluded before AX client enrollment. Bundle ID
/// alone, an unknown owner, or a user-provided executable never establishes this.
func projectionIsSystemUIOwner(bundleIdentifier: String?, executablePath: String?) -> Bool {
    bundleIdentifier == "com.apple.WindowManager"
        && executablePath == "/System/Library/CoreServices/WindowManager.app/Contents/MacOS/WindowManager"
}

/// @canonical projection_inventory_owner_cohort -- the AX enrollment set is
/// visible-window owners plus regular applications, minus excluded owners and
/// any non-positive PID. LaunchServices can list a regular app with no process
/// (Xcode's Device Hub reports -1 for hours); AXObserverCreate(-1) fails, so
/// enrolling it refused every world read. A visible window whose owner PID is
/// dropped stays required by the completeness check, so nothing can vanish.
func projectionInventoryOwnerPids(visibleOwners: Set<pid_t>, regularApplications: [pid_t],
                                  excluded: Set<pid_t>) -> Set<pid_t> {
    visibleOwners.union(regularApplications).subtracting(excluded).filter { $0 > 0 }
}

/// @canonical projection_non_desktop_window -- a CG-visible row is outside the
/// desktop eligibility contract only when every Space it occupies is positively
/// known to be a non-desktop Space (type != 0: native full-screen, tiled system
/// Spaces). Native full-screen Safari's toolbar strip is a layer-0 CG window with
/// no AX counterpart; requiring its classification parks startup indefinitely.
/// An unknown Space, a desktop membership or an unreadable membership keeps the
/// row required, so a failed read can never shrink the visible set.
func projectionNonDesktopOnlyWindowIds(_ ids: Set<Int64>, spaceTypes: [UInt64: Int],
                                       memberships: (Int64) -> [UInt64]?) -> Set<Int64> {
    guard spaceTypes.values.contains(where: { $0 != 0 }) else { return [] }
    return ids.filter { id in
        guard let spaces = memberships(id), !spaces.isEmpty else { return false }
        return spaces.allSatisfy { spaceTypes[$0].map { $0 != 0 } ?? false }
    }
}

/// @canonical projection_attached_child_window -- a CG-visible row with no AX
/// window is outside the tiling inventory only when the window server positively
/// reports it attached to a parent that is visible, owned by the same process and
/// AX-classified in this same sweep (or to another row already proven attached).
/// An application's child windows (a popover-style panel under a toolbar button, a
/// sheet) are layer-0 CG windows that its `AXWindows` never lists; they move with
/// their parent, which is the tile. An unknown, absent or foreign parent, or one
/// this sweep did not classify, keeps the row required, so a failed parent read
/// can never shrink the visible set.
func projectionAttachedChildWindowIds(_ unresolved: Set<Int64>, owners: [Int64: pid_t], classified: Set<Int64>,
                                      parents: [Int64: Int64]) -> Set<Int64> {
    var attached: Set<Int64> = []
    var grew = true
    while grew {
        grew = false
        for id in unresolved where !attached.contains(id) {
            guard let parent = parents[id], parent > 0, parent != id,
                  let owner = owners[id], owner > 0, owners[parent] == owner,
                  classified.contains(parent) || attached.contains(parent) else { continue }
            attached.insert(id); grew = true
        }
    }
    return attached
}

@_silgen_name("_AXUIElementGetWindow")
private func projectionAXWindowID(_ element: AXUIElement,
                                  _ windowId: UnsafeMutablePointer<CGWindowID>) -> AXError

struct ProjectionAXWindowIdentity: Equatable, Sendable {
    let windowId: CGWindowID
    let pid: pid_t
}

/// Uses the owner-PID/CGWindowID identity bridge. AX wrappers alone are never
/// evidence that a recycled ID is unchanged.
func liveProjectionAXWindowIdentity(_ element: AXUIElement) -> ProjectionAXWindowIdentity? {
    try? liveProjectionAXWindowIdentityResult(element).get()
}

/// Preserve an external messaging failure separately from an observed identity change.
func liveProjectionAXWindowIdentityResult(_ element: AXUIElement,
                                         beforeRead: () -> ProjectionObservationFailure? = { nil })
    -> Result<ProjectionAXWindowIdentity, ProjectionObservationFailure> {
    var windowId: CGWindowID = 0
    var pid: pid_t = 0
    if let failure = beforeRead() { return .failure(failure) }
    let windowError = projectionAXWindowID(element, &windowId)
    guard windowError == .success else {
        return .failure(.init(code: "ax_window_identity_read_failed:\(windowError.rawValue)"))
    }
    if let failure = beforeRead() { return .failure(failure) }
    let pidError = AXUIElementGetPid(element, &pid)
    guard pidError == .success else {
        return .failure(.init(code: "ax_window_owner_read_failed:\(pidError.rawValue)"))
    }
    guard windowId > 0, pid > 0 else {
        return .failure(.init(code: "ax_window_identity_invalid:id=\(windowId),pid=\(pid)"))
    }
    return .success(ProjectionAXWindowIdentity(windowId: windowId, pid: pid))
}

/// The process the window server names as a window's owner.
struct ProjectionWindowOwner: Equatable, Sendable {
    let pid: pid_t
    let name: String
}

struct ProjectionObservationFailure: Error, Equatable, Sendable {
    let code: String
    /// Visible window-server IDs this failure could not classify. A window that
    /// never had an AX row ends without an AX event, so its window-server
    /// Space notification is the only evidence that can retire the failure.
    let unresolvedWindowIds: Set<Int64>
    /// Who owns those windows, where the window server said. Evidence for
    /// `ProjectionUnreadableWindows`; a failure without it blames no window.
    let unresolvedOwners: [Int64: ProjectionWindowOwner]
    /// The window server can identify this display even when its Space is unknown.
    let unavailableDisplay: String?
    init(code: String, unresolvedWindowIds: Set<Int64> = [], unresolvedOwners: [Int64: ProjectionWindowOwner] = [:],
         unavailableDisplay: String? = nil) {
        self.unavailableDisplay = unavailableDisplay
        self.code = code; self.unresolvedWindowIds = unresolvedWindowIds; self.unresolvedOwners = unresolvedOwners
    }
}

/// Reserve the whole fixed message allowance before every external call. A
/// shared AX element always uses the same cap, so observation/setter lanes cannot
/// race to relax each other's deadline near the end of a read.
func projectionAXReadBudgetAllowsCall(started: UInt64, now: UInt64) -> Bool {
    guard now >= started else { return false }
    return now - started <= TargetedProjectionSnapshot.axTotalReadBudgetNs
        - TargetedProjectionSnapshot.axMessageBudgetNs
}

struct TargetedWindowObservation: Equatable, Sendable {
    let windowId: Int64
    let pid: pid_t
    let frame: Frame
    let role: String
    let subrole: String
    let title: String
    let resizable: Bool
    let movable: Bool
    let minimized: Bool
    let onscreen: Bool
    var appName: String = ""
}

struct ProjectionWindowAttributeBatch: Equatable, Sendable {
    let frame: Frame
    let role: String
    let subrole: String
    let minimized: Bool
    let title: String
}

func projectionWindowReadAttributes() -> [CFString] {
    [kAXPositionAttribute as CFString, kAXSizeAttribute as CFString, kAXRoleAttribute as CFString,
     kAXSubroleAttribute as CFString, kAXMinimizedAttribute as CFString, kAXTitleAttribute as CFString]
}

/// @canonical projection_window_attribute_batch -- one SDK batch retains per-slot error semantics.
/// Only an explicitly absent title is optional; unknown mandatory attributes never prove ineligibility.
func projectionDecodeWindowAttributes(_ copiedValues: CFArray?)
    -> Result<ProjectionWindowAttributeBatch, ProjectionObservationFailure> {
    let attributes = projectionWindowReadAttributes()
    guard var values = copiedValues as? [AnyObject], values.count == attributes.count else {
        return .failure(.init(code: "ax_attribute_batch_malformed"))
    }
    for index in values.indices where CFGetTypeID(values[index]) == AXValueGetTypeID() {
        let value = unsafeDowncast(values[index], to: AXValue.self)
        if AXValueGetType(value) == .axError {
            var error = AXError.success
            guard AXValueGetValue(value, .axError, &error) else {
                return .failure(.init(code: "ax_attribute_error_malformed:\(attributes[index])"))
            }
            if index == 5, error == .noValue { values[index] = "" as NSString }
            else { return .failure(.init(code: "ax_attribute_read_failed:\(attributes[index]):\(error.rawValue)")) }
        }
    }
    guard CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID(),
          CFGetTypeID(values[2]) == CFStringGetTypeID(), CFGetTypeID(values[3]) == CFStringGetTypeID(),
          CFGetTypeID(values[4]) == CFBooleanGetTypeID(), CFGetTypeID(values[5]) == CFStringGetTypeID(),
          let role = values[2] as? String, let subrole = values[3] as? String,
          let minimized = values[4] as? Bool, let title = values[5] as? String else {
        return .failure(.init(code: "ax_attribute_type_mismatch"))
    }
    let positionValue = unsafeDowncast(values[0], to: AXValue.self), sizeValue = unsafeDowncast(values[1], to: AXValue.self)
    var position = CGPoint.zero, size = CGSize.zero
    guard AXValueGetType(positionValue) == .cgPoint, AXValueGetType(sizeValue) == .cgSize,
          AXValueGetValue(positionValue, .cgPoint, &position), AXValueGetValue(sizeValue, .cgSize, &size),
          position.x.isFinite, position.y.isFinite, size.width.isFinite, size.height.isFinite else {
        return .failure(.init(code: "ax_frame_read_failed"))
    }
    return .success(.init(frame: Frame(x: position.x, y: position.y, w: size.width, h: size.height),
                          role: role, subrole: subrole, minimized: minimized, title: title))
}

struct ProjectionWindowHandle: @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t
    let windowId: Int64
}

struct ProjectionWindowReadback: Sendable {
    let handle: ProjectionWindowHandle
    let observation: TargetedWindowObservation
    let observerGeneration: UInt64
    let completedUptimeNs: UInt64
}

struct ProjectionWindowInventory: Sendable {
    let handles: [ProjectionWindowHandle]
    let visibleWindowIds: Set<Int64>
    let ownerPids: Set<pid_t>
    let ignoredWindowIds: Set<Int64>
    /// Visible windows AX did not list. They are never part of the authorized
    /// cohort. The CG owner must corroborate any provisional isolation.
    let unreadWindows: [Int64: ProjectionWindowOwner]
    /// The window server's name for each owner of a visible window.
    let ownerNames: [pid_t: String]
    /// Failed per-owner reads are separate from failures of the inventory itself.
    let unavailableOwners: [pid_t: String]
    /// Raw desktop membership before filtering attached and unreadable windows.
    let sampledOwners: [Int64: pid_t]?
    init(handles: [ProjectionWindowHandle], visibleWindowIds: Set<Int64>, ownerPids: Set<pid_t>, ignoredWindowIds: Set<Int64> = [],
         unreadWindows: [Int64: ProjectionWindowOwner] = [:], ownerNames: [pid_t: String] = [:],
         unavailableOwners: [pid_t: String] = [:], sampledOwners: [Int64: pid_t]? = nil) {
        self.unavailableOwners = unavailableOwners; self.sampledOwners = sampledOwners
        self.handles = handles; self.visibleWindowIds = visibleWindowIds; self.ownerPids = ownerPids; self.ignoredWindowIds = ignoredWindowIds
        self.unreadWindows = unreadWindows; self.ownerNames = ownerNames
    }
}

protocol TargetedProjectionWindowReading: Sendable {
    var supportsCacheAudit: Bool { get }
    func visibleDesktopWindowIds() -> Set<Int64>?
    func auditInventory(ignored: [ProjectionWindowHandle], beforeExternalCall: @escaping @Sendable () -> ProjectionObservationFailure?)
        -> Result<ProjectionWindowInventory, ProjectionObservationFailure>
    func auditRead(handle: ProjectionWindowHandle, beforeExternalCall: @escaping @Sendable () -> ProjectionObservationFailure?)
        -> Result<TargetedWindowObservation, ProjectionObservationFailure>
    func inventory(enrollOwners: (Set<pid_t>) -> Result<Void, ProjectionObservationFailure>)
        -> Result<ProjectionWindowInventory, ProjectionObservationFailure>
    /// The same read, allowed to finish without the visible windows in `tolerating`
    /// when AX does not list them (see `ProjectionUnreadableWindows`). A reader
    /// without this tolerates nothing.
    func inventory(enrollOwners: (Set<pid_t>) -> Result<Void, ProjectionObservationFailure>, tolerating: Set<Int64>)
        -> Result<ProjectionWindowInventory, ProjectionObservationFailure>
    func auditInventory(ignored: [ProjectionWindowHandle], tolerating: Set<Int64>,
                        beforeExternalCall: @escaping @Sendable () -> ProjectionObservationFailure?)
        -> Result<ProjectionWindowInventory, ProjectionObservationFailure>
    func focusedElement(pid: pid_t) -> Result<AXUIElement?, ProjectionObservationFailure>
    func read(element: AXUIElement?, pid: pid_t, expectedWindowId: Int64?)
        -> Result<TargetedWindowObservation, ProjectionObservationFailure>
    func freshWindowHandle(pid: pid_t, windowId: Int64) -> Result<ProjectionWindowHandle, ProjectionObservationFailure>
    /// The window-server ID behind an AX element, when it can be told without
    /// reading the window; nil when it cannot.
    func windowId(of element: AXUIElement) -> Int64?
}

extension TargetedProjectionWindowReading {
    var supportsCacheAudit: Bool { false }
    func visibleDesktopWindowIds() -> Set<Int64>? { nil }
    func windowId(of element: AXUIElement) -> Int64? { nil }
    func auditInventory(ignored: [ProjectionWindowHandle], beforeExternalCall: @escaping @Sendable () -> ProjectionObservationFailure?)
        -> Result<ProjectionWindowInventory, ProjectionObservationFailure> { .failure(.init(code: "cache_audit_reader_unsupported")) }
    func auditRead(handle: ProjectionWindowHandle, beforeExternalCall: @escaping @Sendable () -> ProjectionObservationFailure?)
        -> Result<TargetedWindowObservation, ProjectionObservationFailure> { .failure(.init(code: "cache_audit_reader_unsupported")) }
    func freshWindowHandle(pid: pid_t, windowId: Int64) -> Result<ProjectionWindowHandle, ProjectionObservationFailure> {
        .failure(.init(code: "effect_fresh_handle_reader_unavailable"))
    }
    func inventory(enrollOwners: (Set<pid_t>) -> Result<Void, ProjectionObservationFailure>)
        -> Result<ProjectionWindowInventory, ProjectionObservationFailure> {
        .failure(.init(code: "world_inventory_reader_unavailable"))
    }
    func inventory(enrollOwners: (Set<pid_t>) -> Result<Void, ProjectionObservationFailure>, tolerating: Set<Int64>)
        -> Result<ProjectionWindowInventory, ProjectionObservationFailure> { inventory(enrollOwners: enrollOwners) }
    func auditInventory(ignored: [ProjectionWindowHandle], tolerating: Set<Int64>,
                        beforeExternalCall: @escaping @Sendable () -> ProjectionObservationFailure?)
        -> Result<ProjectionWindowInventory, ProjectionObservationFailure> {
        auditInventory(ignored: ignored, beforeExternalCall: beforeExternalCall)
    }
}

/// @canonical projection_unresolved_window_split -- of the visible rows no read
/// classified, the ones the caller tolerates are left out and every other one
/// still fails the read. Tolerance never covers a row the caller did not name.
func projectionSplitUnresolvedWindows(_ unresolved: Set<Int64>, tolerated: Set<Int64>,
                                      owners: [Int64: ProjectionWindowOwner])
    -> (left: [Int64: ProjectionWindowOwner], required: Set<Int64>) {
    let left = unresolved.intersection(tolerated)
    return (Dictionary(uniqueKeysWithValues: left.map { ($0, owners[$0] ?? ProjectionWindowOwner(pid: 0, name: "")) }),
            unresolved.subtracting(left))
}

/// The exceptional owner query requires one exact candidate; aliases, foreign owners and unknown
/// identities are refusals rather than a guessed replacement for the immutable registered target.
func projectionUniqueFreshWindowHandle(_ candidates: [ProjectionWindowHandle], pid: pid_t, windowId: Int64)
    -> Result<ProjectionWindowHandle, ProjectionObservationFailure> {
    guard pid > 0, windowId > 0, candidates.allSatisfy({ $0.pid == pid && $0.windowId > 0 }) else {
        return .failure(.init(code: "effect_fresh_handle_foreign_or_unknown_identity"))
    }
    let matching = candidates.filter { $0.windowId == windowId }
    guard matching.count == 1 else {
        return .failure(.init(code: matching.isEmpty ? "effect_fresh_handle_missing" : "effect_fresh_handle_alias_ambiguous"))
    }
    return .success(matching[0])
}

func projectionEffectRefreshBudgetAllowsCall(started: UInt64, now: UInt64) -> Bool {
    now >= started && now - started <= TargetedProjectionSnapshot.effectRefreshTotalBudgetNs
        - TargetedProjectionSnapshot.effectRefreshMessageBudgetNs
}
