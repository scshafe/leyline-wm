import Foundation
import LeylineModel

struct ResidentSpaceTarget: Equatable, Sendable {
    let spaceKey: String
    let displayId: String

    static func focusedContext(in world: JSONValue) -> JSONValue? {
        ["active_context", "focus"].compactMap { world.at(path: $0) }.first { $0.objectValue != nil }
    }

    static func focused(in world: JSONValue) -> ResidentSpaceTarget? {
        guard let context = focusedContext(in: world),
              context.at(path: "space_identity_available")?.boolValue != false,
              world.at(path: "space_identity_available")?.boolValue != false,
              let space = context.at(path: "space_key")?.stringValue, !space.isEmpty, !space.contains("runtime:"),
              let display = context.at(path: "display_id")?.stringValue, !display.isEmpty else { return nil }
        return ResidentSpaceTarget(spaceKey: space, displayId: display)
    }

    func isVisible(in world: JSONValue) -> Bool {
        guard !spaceKey.isEmpty, !spaceKey.contains("runtime:"), !displayId.isEmpty,
              world.at(path: "space_identity_available")?.boolValue != false else { return false }
        let contexts = [Self.focusedContext(in: world)].compactMap { $0 }
            + (world.at(path: "space_contexts")?.arrayValue ?? []) + (world.at(path: "windows")?.arrayValue ?? [])
        return contexts.contains {
            $0.at(path: "space_key")?.stringValue == spaceKey && $0.at(path: "display_id")?.stringValue == displayId
                && $0.at(path: "space_visible")?.boolValue != false && $0.at(path: "space_identity_available")?.boolValue != false
        }
    }
}

enum ResidentLifecycleAction: String, Sendable { case start, stop, restart, hardReset = "hard_reset" }

/// Typed menu intents enter the same controller as keyboard and socket actions.
struct ResidentMenuAction: Sendable {
    let actionID: String
    let arguments: JSONValue
    let target: ResidentSpaceTarget
    let expectedRevision: UInt64
}

struct ResidentWindowMenuEntry: Equatable, Sendable {
    let windowID: Int64
    let title: String
    let target: ResidentSpaceTarget
    let pid: Int64?
    let windowGeneration: Int64?
    let observerEpoch: String?
    let obscured: Bool
    let selectable: Bool
}

/// @canonical resident_controls_projection -- pure revision projection. Opening
/// a menu freezes its target and entries; live authority still gates each action.
struct ResidentControlsState: Sendable {
    private(set) var revision: UInt64 = 0
    private(set) var currentTarget: ResidentSpaceTarget?
    private(set) var managementEnabled: Bool?
    private(set) var menuTracking = false
    private(set) var menuTarget: ResidentSpaceTarget?
    private(set) var menuManagementEnabled: Bool?
    private(set) var menuWindows: [ResidentWindowMenuEntry] = []
    private(set) var currentWindows: [ResidentWindowMenuEntry] = []
    private(set) var globallyRunning = true
    private(set) var desiredRunning: Bool?
    private(set) var status = "Starting"
    private(set) var unavailableReason: String?
    /// Labels of the windows a layout pass gave up on, in window-ID order.
    private(set) var setAsideWindows: [String] = []
    private var observedWindows: [ResidentWindowMenuEntry] = []
    private var menuRevision: UInt64 = 0
    private var liveWorld: JSONValue = .object([:])

    mutating func receive(revision: UInt64, world: JSONValue) {
        guard revision >= self.revision, let object = world.objectValue else { return }
        self.revision = revision
        let previous = liveWorld
        liveWorld = world
        let context = ResidentSpaceTarget.focusedContext(in: world)?.objectValue
        currentTarget = ResidentSpaceTarget.focused(in: world)
        if let target = currentTarget {
            managementEnabled = object["space_activation"]?.objectValue?[target.spaceKey]?.boolValue
                ?? context?["space_enabled"]?.boolValue ?? true
        } else { managementEnabled = nil }
        globallyRunning = object["resident_running"]?.boolValue ?? globallyRunning
        desiredRunning = object["desired_running"]?.boolValue
        if world.at(path: "windows") != previous.at(path: "windows")
            || world.at(path: "model_state.arrangement") != previous.at(path: "model_state.arrangement")
            || world.at(path: "space_activation") != previous.at(path: "space_activation")
            || world.at(path: "observer_epoch") != previous.at(path: "observer_epoch") {
            observedWindows = Self.windowEntries(world: world)
        }
        let windows = world.at(path: "windows")?.arrayValue ?? []
        let refused = windows.filter { row in
            row.at(path: "set_aside")?.stringValue != nil && row.at(path: "destroyed")?.boolValue != true
        }
        let ordered = refused.sorted { left, right in
            let leftID = left.at(path: "window_id")?.intValue ?? 0
            let rightID = right.at(path: "window_id")?.intValue ?? 0
            return leftID < rightID
        }
        setAsideWindows = ordered.map(Self.windowLabel)
        // Unreadable windows have no row. The observer supplies their labels.
        for entry in world.at(path: "observation.unreadable_windows")?.arrayValue ?? [] {
            let app = entry.at(path: "app")?.stringValue ?? ""
            let id = entry.at(path: "window_id")?.intValue ?? 0
            let label = app.isEmpty ? "Window \(id)" : app
            setAsideWindows.append(label + " (not readable)")
        }
        currentWindows = observedWindows.filter { $0.target == currentTarget }
        let result = object["last_result"]
        let fault = ["failed", "refused"].contains(result?.at(path: "status")?.stringValue ?? "")
            ? result?.at(path: "reason")?.stringValue : nil
        let residentReason: String? = object["resident_unavailable_reason"]?.stringValue ?? fault
            ?? ResidentActionController.pendingLayoutReason(world)
        let observationReason: String? = object["observation"]?.at(path: "world_failure_code")?.stringValue
            ?? object["observation"]?.at(path: "failure_code")?.stringValue
            ?? world.worldIncompleteCause
        let spaceReason: String? = currentTarget == nil ? "space_identity_unavailable" : nil
        // `world_incomplete` is a summary. While the world is still incomplete the
        // status names the condition that makes it so.
        // A start that is waiting published the reason its last attempt ended with; if
        // the world has gone incomplete since, that is the live cause.
        let waiting = object["resident_starting"]?.boolValue == true && world.worldComplete == false
        let namedCause = residentReason == "world_incomplete" || waiting ? world.worldIncompleteCause : nil
        unavailableReason = namedCause ?? residentReason ?? observationReason ?? spaceReason
        status = object["resident_status"]?.stringValue
            ?? (globallyRunning ? (currentTarget == nil ? "Space unavailable" : "Running") : "Stopped")
    }

    /// The status row's wording for a machine-readable reason.
    static func humanReason(_ code: String) -> String {
        let reason = code.lowercased()
        if reason.contains("session_locked") { return "Desktop locked" }
        if reason.contains("input_monitoring") || reason == "resident_input_unavailable" { return "Input Monitoring permission needed" }
        if reason.contains("trust") || reason.contains("permission") { return "Accessibility permission needed" }
        if reason.contains("journal") || reason.contains("persistence") || reason.contains("store_invalid") { return "Saved state needs recovery" }
        if reason.contains("geometry") || reason.contains("config") || reason.contains("settings") { return "Check Leyline settings" }
        if reason.contains("maintenance") { return "Recovery in progress" }
        if reason.contains("space") { return "Space unavailable" }
        if reason.contains("display") { return "Display information unavailable" }
        if reason.contains("minimum") || reason.contains("constraint") { return "Windows cannot fit this layout" }
        if reason.contains("window") || reason.contains("observation") || reason.contains("world_incomplete") {
            return "Window information unavailable"
        }
        return "Action unavailable"
    }

    /// Local UI only. The clipboard report never includes application labels.
    var tilingAdvice: String {
        if desiredRunning == false { return "Choose Start Leyline to resume tiling." }
        if managementEnabled == false { return "Turn on management for this Space in the Leyline menu." }
        if !setAsideWindows.isEmpty {
            return "Some windows could not be placed. Activate the app after 30 seconds to retry placement. Restart Leyline to retry unreadable windows."
        }
        if let reason = unavailableReason?.lowercased() {
            if reason.contains("minimum") || reason.contains("constraint") {
                return "The windows need more room. Move a window to another Space or drag to its smallest size to check a learned limit."
            }
            if reason.contains("geometry") || reason.contains("config") {
                return "Check the spacing and corner radius in Settings → Appearance, then apply valid values."
            }
            if reason.contains("space") || reason.contains("display") {
                return "Return to a desktop and focus a window after the display transition."
            }
            if Self.humanReason(reason).contains("permission") { return "Check both permissions below, then restart Leyline." }
            if reason.contains("journal") || reason.contains("persistence") { return "Open Leyline Recovery to inspect saved state." }
        }
        var details: [String] = []
        for row in liveWorld.at(path: "windows")?.arrayValue ?? [] {
            guard let target = currentTarget, row.at(path: "space_key") == .string(target.spaceKey),
                  row.at(path: "destroyed") != .bool(true) else { continue }
            let app = String((row.at(path: "app")?.stringValue ?? "Window").prefix(36))
            if row.at(path: "minimized") == .bool(true) { details.append(app + " is minimized. Restore it from the Dock.") }
            else if row.at(path: "resizable") == .bool(false) { details.append(app + " reports a fixed window size.") }
            else if row.at(path: "eligible") == .bool(false) { details.append(app + " is outside the tiling rules. Try a standard document window.") }
            if details.count == 3 { break }
        }
        if details.isEmpty { return unavailableReason == nil ? "No tiling issues detected on this Space." : "Focus a standard window and try again. Restart Leyline if the problem continues." }
        return details.joined(separator: "\n")
    }

    /// The menu row for windows left untiled; nil when every window took its frame.
    var setAsideSummary: String? {
        switch setAsideWindows.count {
        case 0: return nil
        case 1: return "Not tiled: " + setAsideWindows[0]
        default: return "Not tiled: \(setAsideWindows.count) windows"
        }
    }

    static func windowLabel(_ window: JSONValue) -> String {
        let app = window.at(path: "app")?.stringValue, title = window.at(path: "title")?.stringValue
        let label = [app, title].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " — ")
        return label.isEmpty ? "Window \(window.at(path: "window_id")?.intValue ?? 0)" : label
    }

    var iconState: ResidentStatusIconState {
        if desiredRunning == false || managementEnabled == false { return .off }
        if desiredRunning == nil, status == "Stopped", liveWorld.at(path: "resident_unavailable_reason")?.stringValue == nil { return .off }
        if !globallyRunning || currentTarget == nil || unavailableReason != nil
            || liveWorld.at(path: "management_enabled")?.boolValue == false { return .error }
        return .on
    }

    mutating func menuWillOpen() {
        guard !menuTracking else { return }
        menuTracking = true
        menuTarget = currentTarget
        menuManagementEnabled = managementEnabled
        menuWindows = currentWindows
        menuRevision = revision
    }
    mutating func menuDidClose() {
        menuTracking = false; menuTarget = nil; menuManagementEnabled = nil; menuWindows = []
    }
    var toggleTarget: ResidentSpaceTarget? { menuTracking ? menuTarget : currentTarget }
    var toggleManagementEnabled: Bool? { menuTracking ? menuManagementEnabled : managementEnabled }
    var windowEntries: [ResidentWindowMenuEntry] { menuTracking ? menuWindows : currentWindows }

    /// A frozen entry is selectable only while its exact lifetime remains known
    /// and its original visible Space remains enabled. Focus changes are harmless.
    func selectionAction(windowID: Int64) -> ResidentMenuAction? {
        guard globallyRunning, let entry = windowEntries.first(where: { $0.windowID == windowID }),
              entry.selectable, targetIsEnabled(entry.target),
              let live = observedWindows.first(where: { $0.windowID == windowID }),
              live.selectable, live.target == entry.target, live.pid == entry.pid,
              live.windowGeneration == entry.windowGeneration, live.observerEpoch == entry.observerEpoch else { return nil }
        var arguments: JSONObject = ["window_id": .int(windowID)]
        if let pid = entry.pid { arguments["expected_pid"] = .int(pid) }
        if let lifetime = entry.windowGeneration { arguments["expected_window_generation"] = .int(lifetime) }
        if let epoch = entry.observerEpoch { arguments["expected_observer_epoch"] = .string(epoch) }
        return ResidentMenuAction(actionID: "window.select", arguments: .object(arguments),
            target: entry.target, expectedRevision: menuTracking ? menuRevision : revision)
    }

    func targetIsEnabled(_ target: ResidentSpaceTarget) -> Bool {
        guard liveWorld.managementEnabled,
              liveWorld.at(path: "persistence_available")?.boolValue != false,
              liveWorld.worldComplete != false,
              liveWorld.at(path: "space_identity_available")?.boolValue != false else { return false }
        if liveWorld.at(path: "space_activation")?.objectValue?[target.spaceKey]?.boolValue == false { return false }
        let contexts = (liveWorld.at(path: "space_contexts")?.arrayValue ?? [])
            + [liveWorld.at(path: "active_context"), liveWorld.at(path: "focus")].compactMap { $0 }
        return contexts.contains {
            $0.at(path: "space_key")?.stringValue == target.spaceKey
                && $0.at(path: "display_id")?.stringValue == target.displayId
                && $0.at(path: "space_identity_available")?.boolValue != false
                && $0.at(path: "space_visible")?.boolValue != false
                && $0.at(path: "space_enabled")?.boolValue == true
        }
    }

    private static func windowEntries(world: JSONValue) -> [ResidentWindowMenuEntry] {
        // Membership is an authored model fact, including buried stack members.
        // Traversal reads bindings only; menu projection never allocates geometry.
        var membership = Set<Int64>()
        var obscured = Set<Int64>()
        func readBindings(_ arrangement: JSONValue) {
            for binding in (arrangement.at(path: "bindings")?.objectValue ?? [:]).values {
                if let nested = binding.at(path: "nested"), nested.objectValue != nil { readBindings(nested) }
                else {
                    let members = Arrangement.memberIDs(binding)
                    membership.formUnion(members)
                    obscured.formUnion(members.dropFirst())
                }
            }
        }
        readBindings(world.at(path: "model_state.arrangement") ?? .object([:]))
        let windows = world.at(path: "windows")?.arrayValue ?? []
        let counts = Dictionary(grouping: windows, by: { $0.at(path: "window_id")?.intValue })
        return windows.compactMap { window -> ResidentWindowMenuEntry? in
            guard let id = window.at(path: "window_id")?.intValue, id > 0, membership.contains(id),
                  counts[id]?.count == 1, window.at(path: "eligible")?.boolValue == true,
                  window.at(path: "managed")?.boolValue != false,
                  window.at(path: "minimized")?.boolValue != true, window.at(path: "destroyed")?.boolValue != true,
                  window.at(path: "space_visible")?.boolValue == true,
                  let space = window.at(path: "space_key")?.stringValue, !space.isEmpty, !space.contains("runtime:"),
                  let display = window.at(path: "display_id")?.stringValue, !display.isEmpty else { return nil }
            let enabled = world.at(path: "space_activation")?.objectValue?[space]?.boolValue
                ?? window.at(path: "space_enabled")?.boolValue
            return ResidentWindowMenuEntry(windowID: id, title: windowLabel(window),
                target: ResidentSpaceTarget(spaceKey: space, displayId: display),
                pid: window.at(path: "pid")?.intValue, windowGeneration: window.at(path: "window_generation")?.intValue,
                observerEpoch: world.at(path: "observer_epoch")?.stringValue,
                obscured: obscured.contains(id), selectable: enabled == true)
        }.sorted { ($0.title.localizedStandardCompare($1.title) == .orderedAscending)
            || ($0.title == $1.title && $0.windowID < $1.windowID) }
    }
}
