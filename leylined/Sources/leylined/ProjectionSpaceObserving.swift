// Independently observed per-display Space context: the vocabulary, the
// canonical display read and the SkyLight-backed observer. Moved verbatim
// from TargetedProjectionSnapshot.swift.
import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import LeylineModel

struct ProjectionSpaceContext: Equatable, Sendable {
    let key: String
    let displayId: String
    let visible: Bool
    /// False for a display whose current Space is native full-screen (or another
    /// non-desktop Space). Its identity is exact, but nothing on it is tiled.
    var desktop: Bool = true
}

/// The Space namespace one SkyLight `SLSCopyManagedDisplaySpaces` read establishes.
/// Desktop (type 0) Spaces carry window membership. Native full-screen and other
/// non-desktop Spaces are recorded only so a display showing one has an exact
/// current context; no window is ever assigned to them.
struct ProjectionSpaceBaseline: Equatable, Sendable {
    struct Space: Equatable, Sendable { let key: String; let displayId: String }
    var desktop: [UInt64: Space] = [:]
    var nonDesktop: [UInt64: Space] = [:]

    static func parse(_ rows: [[String: Any]]) -> Result<ProjectionSpaceBaseline, ProjectionObservationFailure> {
        guard !rows.isEmpty else { return .failure(.init(code: "independent_space_observation_unavailable")) }
        // A malformed Space on a named display does not erase the namespace
        // of a different display. Ambiguous identifiers still fail closed.
        var next = ProjectionSpaceBaseline()
        var seen = Set<String>()
        var firstFailure: ProjectionObservationFailure?
        for row in rows {
            guard let display = row["Display Identifier"] as? String, !display.isEmpty,
                  seen.insert(display).inserted else {
                return .failure(.init(code: "independent_display_space_incomplete"))
            }
            switch parseDisplay(row) {
            case .failure(let failure):
                if failure.code == "independent_space_identity_ambiguous" { return .failure(failure) }
                firstFailure = firstFailure ?? failure
            case .success(let part):
                let known = Set(next.desktop.keys).union(next.nonDesktop.keys)
                guard known.isDisjoint(with: part.desktop.keys), known.isDisjoint(with: part.nonDesktop.keys) else {
                    return .failure(.init(code: "independent_space_identity_ambiguous"))
                }
                next.desktop.merge(part.desktop) { old, _ in old }
                next.nonDesktop.merge(part.nonDesktop) { old, _ in old }
            }
        }
        if next.desktop.isEmpty, let firstFailure { return .failure(firstFailure) }
        return .success(next)
    }

    private static func parseDisplay(_ row: [String: Any]) -> Result<ProjectionSpaceBaseline, ProjectionObservationFailure> {
        var next = ProjectionSpaceBaseline()
        guard let display = row["Display Identifier"] as? String, !display.isEmpty,
              let current = row["Current Space"] as? [String: Any],
              (current["ManagedSpaceID"] as? NSNumber ?? current["id64"] as? NSNumber)?.uint64Value != nil,
              let entries = row["Spaces"] as? [[String: Any]], !entries.isEmpty else {
            return .failure(.init(code: "independent_display_space_incomplete"))
        }
        for entry in entries {
            guard let type = entry["type"] as? Int else { return .failure(.init(code: "independent_space_type_unknown")) }
            let id = (entry["ManagedSpaceID"] as? NSNumber ?? entry["id64"] as? NSNumber)?.uint64Value ?? 0
            let uuid = entry["uuid"] as? String ?? ""
            if type != 0 {
                // Outside the desktop eligibility contract: an unidentified one stays
                // unknown, so a display showing it keeps failing closed.
                guard id > 0, !uuid.isEmpty else { continue }
                guard next.desktop[id] == nil, next.nonDesktop[id] == nil else {
                    return .failure(.init(code: "independent_space_identity_ambiguous"))
                }
                next.nonDesktop[id] = Space(key: "space:uuid:\(uuid)", displayId: display)
                continue
            }
            guard id > 0, !uuid.isEmpty else { return .failure(.init(code: "independent_space_identity_incomplete")) }
            guard next.desktop[id] == nil, next.nonDesktop[id] == nil else {
                return .failure(.init(code: "independent_space_identity_ambiguous"))
            }
            next.desktop[id] = Space(key: "space:uuid:\(uuid)", displayId: display)
        }
        return .success(next)
    }

    /// Every display that has a desktop Space: the displays a context is required for.
    var displays: [String] { Set(desktop.values.map(\.displayId)).sorted() }

    /// The exact current context of one display. A non-desktop current Space is a
    /// known place with nothing to tile, not an unknown one; a Space this baseline
    /// never saw still fails until the next rebaseline.
    func currentContext(display: String, currentSpaceID: UInt64) -> Result<ProjectionSpaceContext, ProjectionObservationFailure> {
        guard desktop.values.contains(where: { $0.displayId == display }) else {
            return .failure(.init(code: "independent_current_display_target_ambiguous"))
        }
        if let space = desktop[currentSpaceID], space.displayId == display {
            return .success(.init(key: space.key, displayId: display, visible: true))
        }
        if let space = nonDesktop[currentSpaceID], space.displayId == display {
            return .success(.init(key: space.key, displayId: display, visible: true, desktop: false))
        }
        return .failure(.init(code: "independent_current_display_space_unavailable"))
    }
}

typealias ProjectionAuditGuard = @Sendable () -> ProjectionObservationFailure?
typealias ProjectionDisplayTopologyRead = @Sendable ([String: Frame], @escaping ProjectionAuditGuard) -> Result<[JSONValue], ProjectionObservationFailure>

/// Canonical display read used by baseline and detached audit. AppKit usable frames are supplied
/// as an immutable mapping; no utility callback reaches NSScreen or changes the canonical cache.
func projectionReadDisplayTopology(_ usable: [String: Frame], beforeCall: @escaping ProjectionAuditGuard)
    -> Result<[JSONValue], ProjectionObservationFailure> {
    if let failure = beforeCall() { return .failure(failure) }
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success else { return .failure(.init(code: "cache_audit_topology_unavailable")) }
    if let failure = beforeCall() { return .failure(failure) }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return .failure(.init(code: "cache_audit_topology_unavailable")) }
    var out: [JSONValue] = []
    for id in ids {
        if let failure = beforeCall() { return .failure(failure) }
        let frame = CGDisplayBounds(id)
        if let failure = beforeCall() { return .failure(failure) }
        let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? ""
        if let failure = beforeCall() { return .failure(failure) }
        var object: JSONObject = ["display_id": .string(uuid), "id": .int(Int64(id)), "main": .bool(id == CGMainDisplayID()),
            "frame": Frame(x: frame.minX, y: frame.minY, w: frame.width, h: frame.height).json,
            "usable_frame_known": .bool(usable[uuid] != nil)]
        if let value = usable[uuid] { object["usable_frame"] = value.json; object["usable"] = value.json }
        out.append(.object(object))
    }
    return .success(out.sorted { ($0.at(path: "id")?.intValue ?? 0) < ($1.at(path: "id")?.intValue ?? 0) })
}

protocol ProjectionSpaceObserving: Sendable {
    func makeAuditProbe() -> (@Sendable (Int64, @escaping @Sendable () -> ProjectionObservationFailure?) -> Result<ProjectionSpaceContext, ProjectionObservationFailure>)?
    func rebaseline() -> Result<Void, ProjectionObservationFailure>
    func context(windowId: Int64) -> Result<ProjectionSpaceContext, ProjectionObservationFailure>
    func currentContexts() -> Result<[ProjectionSpaceContext], ProjectionObservationFailure>
    func occupiesSpace(windowId: Int64) -> Bool
}

extension ProjectionSpaceObserving {
    func makeAuditProbe() -> (@Sendable (Int64, @escaping @Sendable () -> ProjectionObservationFailure?) -> Result<ProjectionSpaceContext, ProjectionObservationFailure>)? { nil }
    func occupiesSpace(windowId: Int64) -> Bool { false }
    func currentContexts() -> Result<[ProjectionSpaceContext], ProjectionObservationFailure> {
        .failure(.init(code: "independent_current_display_space_unavailable"))
    }
}

/// @canonical projection_space_observation -- independent OS Space UUIDs and
/// per-display current membership. Runtime counters and kCGWindowWorkspace are
/// never substituted. Private read ABI follows yabai/src/misc/extern.h and
/// Hammerspoon/extensions/spaces/libspaces.m; missing support fails closed.
final class IndependentProjectionSpaceObserver: ProjectionSpaceObserving, @unchecked Sendable {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias CopyDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopyWindowSpaces = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    /// SLSCopySpacesForWindows selector: every Space kind.
    private static let allSpacesMask: Int32 = 0x7
    private typealias CopyWindowDisplay = @convention(c) (Int32, UInt32) -> Unmanaged<CFString>?
    private typealias CurrentDisplaySpace = @convention(c) (Int32, CFString) -> UInt64
    private typealias QueryWindows = @convention(c) (Int32, CFArray, Int32) -> Unmanaged<CFTypeRef>?
    private typealias CopyQueryIterator = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    private typealias AdvanceIterator = @convention(c) (CFTypeRef) -> Bool
    private typealias IteratorWindowID = @convention(c) (CFTypeRef) -> UInt32
    private let handle: UnsafeMutableRawPointer?
    private let connection: MainConnection?
    private let displays: CopyDisplaySpaces?
    private let windows: CopyWindowSpaces?
    private let windowDisplay: CopyWindowDisplay?
    private let currentSpace: CurrentDisplaySpace?
    private let queryWindows: QueryWindows?
    private let copyQueryIterator: CopyQueryIterator?
    private let advanceIterator: AdvanceIterator?
    private let iteratorWindowID: IteratorWindowID?
    private let iteratorParentID: IteratorWindowID?
    private var baseline = ProjectionSpaceBaseline()
    private var spaces: [UInt64: ProjectionSpaceBaseline.Space] { baseline.desktop }
    private var baselineFailure: ProjectionObservationFailure? = .init(code: "space_not_baselined")

    init() {
        let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL)
        self.handle = handle
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let handle, let pointer = dlsym(handle, name) else { return nil }
            return unsafeBitCast(pointer, to: type)
        }
        connection = symbol("SLSMainConnectionID", as: MainConnection.self)
        displays = symbol("SLSCopyManagedDisplaySpaces", as: CopyDisplaySpaces.self)
        windows = symbol("SLSCopySpacesForWindows", as: CopyWindowSpaces.self)
        windowDisplay = symbol("SLSCopyManagedDisplayForWindow", as: CopyWindowDisplay.self)
        currentSpace = symbol("SLSManagedDisplayGetCurrentSpace", as: CurrentDisplaySpace.self)
        queryWindows = symbol("SLSWindowQueryWindows", as: QueryWindows.self)
        copyQueryIterator = symbol("SLSWindowQueryResultCopyWindows", as: CopyQueryIterator.self)
        advanceIterator = symbol("SLSWindowIteratorAdvance", as: AdvanceIterator.self)
        iteratorWindowID = symbol("SLSWindowIteratorGetWindowID", as: IteratorWindowID.self)
        iteratorParentID = symbol("SLSWindowIteratorGetParentID", as: IteratorWindowID.self)
    }

    deinit { if let handle { dlclose(handle) } }

    /// Freeze the UUID namespace on the canonical lane; utility work reads only this immutable
    /// copy and immutable function pointers, never the observer's mutable baseline dictionaries.
    func makeAuditProbe() -> (@Sendable (Int64, @escaping @Sendable () -> ProjectionObservationFailure?) -> Result<ProjectionSpaceContext, ProjectionObservationFailure>)? {
        guard baselineFailure == nil, connection != nil, windows != nil, windowDisplay != nil, currentSpace != nil else { return nil }
        let namespace = spaces
        return { [self] id, beforeCall in
            guard id > 0, id <= Int64(UInt32.max) else { return .failure(.init(code: "cache_audit_space_identity_invalid")) }
            if let failure = beforeCall() { return .failure(failure) }
            let cid = self.connection!()
            if let failure = beforeCall() { return .failure(failure) }
            guard let raw = self.windows!(cid, Self.allSpacesMask, [NSNumber(value: id)] as CFArray)?.takeRetainedValue(),
                  let memberships = raw as? [NSNumber], memberships.count == 1,
                  let space = namespace[memberships[0].uint64Value] else { return .failure(.init(code: "cache_audit_space_unknown")) }
            if let failure = beforeCall() { return .failure(failure) }
            guard let display = self.windowDisplay!(cid, UInt32(id))?.takeRetainedValue(),
                  display as String == space.displayId else { return .failure(.init(code: "cache_audit_display_changed")) }
            if let failure = beforeCall() { return .failure(failure) }
            let current = self.currentSpace!(cid, display)
            guard current > 0 else { return .failure(.init(code: "cache_audit_space_unknown")) }
            return .success(.init(key: space.key, displayId: space.displayId, visible: current == memberships[0].uint64Value))
        }
    }

    func rebaseline() -> Result<Void, ProjectionObservationFailure> {
        baseline = ProjectionSpaceBaseline()
        guard let connection, let displays, windows != nil, windowDisplay != nil, currentSpace != nil,
              let raw = displays(connection())?.takeRetainedValue(),
              let rows = raw as? [[String: Any]], !rows.isEmpty else {
            baselineFailure = .init(code: "independent_space_observation_unavailable")
            return .failure(baselineFailure!)
        }
        switch ProjectionSpaceBaseline.parse(rows) {
        case .failure(let failure):
            baselineFailure = failure
            return .failure(failure)
        case .success(let next):
            baseline = next
            baselineFailure = nil
            return .success(())
        }
    }

    func context(windowId: Int64) -> Result<ProjectionSpaceContext, ProjectionObservationFailure> {
        if let baselineFailure { return .failure(baselineFailure) }
        guard windowId > 0, windowId <= Int64(UInt32.max), let connection, let windows,
              let windowDisplay, let currentSpace else { return .failure(.init(code: "independent_space_observation_unavailable")) }
        let cid = connection()
        let ids = [NSNumber(value: windowId)] as CFArray
        guard let rawDisplay = windowDisplay(cid, UInt32(windowId))?.takeRetainedValue() else {
            return .failure(.init(code: "independent_window_space_unknown_or_ambiguous"))
        }
        let display = rawDisplay as String
        guard let raw = windows(cid, Self.allSpacesMask, ids)?.takeRetainedValue(),
              let memberships = raw as? [NSNumber], memberships.count == 1,
              let space = spaces[memberships[0].uint64Value], display == space.displayId else {
            return .failure(.init(code: "independent_window_space_unknown_or_ambiguous", unavailableDisplay: display))
        }
        let activeId = currentSpace(cid, rawDisplay)
        guard activeId > 0 else {
            return .failure(.init(code: "independent_current_display_space_unavailable", unavailableDisplay: display))
        }
        return .success(.init(key: space.key, displayId: space.displayId,
                             visible: memberships[0].uint64Value == activeId))
    }

    /// Any Space counts, including one created after the baseline or a fullscreen
    /// Space; a destroyed window belongs to none.
    func occupiesSpace(windowId: Int64) -> Bool {
        guard windowId > 0, windowId <= Int64(UInt32.max), let connection, let windows,
              let raw = windows(connection(), Self.allSpacesMask, [NSNumber(value: windowId)] as CFArray)?.takeRetainedValue(),
              let memberships = raw as? [NSNumber] else { return false }
        return !memberships.isEmpty
    }

    /// Fresh Space-type read for the inventory guard. Uses only immutable function
    /// pointers, so the detached audit lane may call it; any failed read returns
    /// the empty set (every row stays required).
    func nonDesktopOnlyWindowIds(_ ids: Set<Int64>) -> Set<Int64> {
        guard !ids.isEmpty, let connection, let displays, let windows else { return [] }
        let cid = connection()
        guard let raw = displays(cid)?.takeRetainedValue(), let rows = raw as? [[String: Any]], !rows.isEmpty else { return [] }
        var types: [UInt64: Int] = [:]
        for row in rows {
            guard let entries = row["Spaces"] as? [[String: Any]] else { return [] }
            for entry in entries {
                guard let type = entry["type"] as? Int,
                      let id = (entry["ManagedSpaceID"] as? NSNumber ?? entry["id64"] as? NSNumber)?.uint64Value, id > 0,
                      types[id] == nil else { return [] }
                types[id] = type
            }
        }
        return projectionNonDesktopOnlyWindowIds(ids, spaceTypes: types) { id in
            guard id > 0, id <= Int64(UInt32.max),
                  let raw = windows(cid, Self.allSpacesMask, [NSNumber(value: id)] as CFArray)?.takeRetainedValue() else { return nil }
            return (raw as? [NSNumber])?.map(\.uint64Value)
        }
    }

    /// Fresh window-server parent read for the inventory guard: the attached
    /// (child-window) relation, keyed by child ID. Uses only immutable function
    /// pointers, like `nonDesktopOnlyWindowIds`. A window the server does not
    /// return, a parentless window and any missing symbol or failed query leave
    /// the ID absent, so the caller keeps that row required.
    func windowParents(_ ids: Set<Int64>) -> [Int64: Int64] {
        let wanted = ids.filter { $0 > 0 && $0 <= Int64(UInt32.max) }
        guard !wanted.isEmpty, wanted.count <= Int(Int32.max), let connection, let queryWindows, let copyQueryIterator,
              let advanceIterator, let iteratorWindowID, let iteratorParentID else { return [:] }
        let list = wanted.sorted().map { NSNumber(value: UInt32($0)) } as CFArray
        guard let query = queryWindows(connection(), list, Int32(wanted.count))?.takeRetainedValue(),
              let iterator = copyQueryIterator(query)?.takeRetainedValue() else { return [:] }
        var parents: [Int64: Int64] = [:]
        // The server returns at most one row per requested ID; the bound only
        // stops a misbehaving iterator from holding the observation lane.
        for _ in 0..<wanted.count {
            guard advanceIterator(iterator) else { break }
            let id = Int64(iteratorWindowID(iterator)), parent = Int64(iteratorParentID(iterator))
            if wanted.contains(id), parent > 0 { parents[id] = parent }
        }
        return parents
    }

    /// The only no-window Space target is an exact OS display UUID.
    func currentContexts() -> Result<[ProjectionSpaceContext], ProjectionObservationFailure> {
        if let baselineFailure { return .failure(baselineFailure) }
        guard let connection, let currentSpace else {
            return .failure(.init(code: "independent_current_display_space_unavailable"))
        }
        let cid = connection()
        var contexts: [ProjectionSpaceContext] = []
        for display in baseline.displays {
            switch baseline.currentContext(display: display, currentSpaceID: currentSpace(cid, display as CFString)) {
            case .success(let context): contexts.append(context)
            case .failure: continue // matched against the active display list at publication
            }
        }
        guard !contexts.isEmpty else { return .failure(.init(code: "independent_current_display_space_unavailable")) }
        return .success(contexts)
    }
}
