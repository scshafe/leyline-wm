import CoreGraphics
import Foundation
import LeylineModel

/// A passive pointer sample. The tap never claims mouse input or queries windows.
struct ResizePointer: Sendable {
    enum Phase { case down, drag, up, cancel }
    let phase: Phase
    let point: CGPoint
    let time: UInt64
    var learn = true
}

/// @canonical native_resize -- match one edge gesture to a real, anchored
/// change in window size. Adjacent windows may both hit-test at a shared gap.
struct NativeResize: Sendable {
    static let action = "native.resize"
    static let hitSlop = 10.0
    static let pressureDistance = 18.0
    static let settleNs: UInt64 = 80_000_000
    static let sampleNs: UInt64 = 16_666_667

    struct Axis: Sendable {
        let edge: NavDirection
        let start: Double
        let down: Double
        var size: Double
        var lastMotion: UInt64
        var pointerAtMotion: Double
        var furthestInward: Double?
        var moved = false
        var confirmed = false

        mutating func sample(size actual: Double, pointer: Double, time: UInt64, released: Bool) {
            let inward = edge == .west || edge == .north ? 1.0 : -1.0
            // Reversing away from a stop discards earlier pressure. Jitter
            // of up to two points is normal at a stationary edge.
            let travel = pointer * inward
            if abs(actual - size) > 1 || travel < (furthestInward ?? travel) - 2 {
                furthestInward = travel
                lastMotion = time
                pointerAtMotion = pointer
            } else { furthestInward = max(travel, furthestInward ?? travel) }
            if abs(actual - size) > 1 {
                size = actual
                moved = true
            }
            // Require actual shrink, then further inward travel against a
            // stationary edge. A paused drag or a delayed frame alone is weak.
            confirmed = released && start - actual > 4 && time >= lastMotion + NativeResize.settleNs
                && (pointer - pointerAtMotion) * inward >= NativeResize.pressureDistance
                && (pointer - down) * inward >= start - actual + NativeResize.pressureDistance
        }
    }

    let id: Int64
    let owner: Int64
    let generation: Int64
    let space: String
    let display: JSONValue
    let epoch: JSONValue
    let topology: JSONValue
    let topologyRevision: JSONValue?
    let before: Frame
    var frame: Frame
    var horizontal: Axis?
    var vertical: Axis?
    var released = false
    private(set) var frameChanged = false
    // A stationary edge still gathers pressure evidence. Only button-up
    // needs a fresh plan when the window has not changed since the last sample.
    var needsLayout: Bool { moved && (released || frameChanged) }
    var moved: Bool { horizontal?.moved == true || vertical?.moved == true }

    init?(window: JSONValue, world: JSONValue, down: ResizePointer) {
        guard let id = window.at(path: "window_id")?.intValue, id > 0,
              let owner = window.at(path: "pid")?.intValue, owner > 0,
              let generation = window.at(path: "window_generation")?.intValue, generation > 0,
              let space = window.at(path: "space_key")?.stringValue,
              let display = window.at(path: "display_id"), let epoch = world.at(path: "observer_epoch"),
              let topology = world.at(path: "topology"), let f = Frame.from(window.at(path: "frame")),
              window.at(path: "resizable") == .bool(true), window.isLiveEnabledWindow,
              window.at(path: "onscreen") != .bool(false), window.at(path: "eligible") == .bool(true) else { return nil }
        let p = down.point, slop = Self.hitSlop
        guard p.x >= f.x - slop, p.x <= f.maxX + slop, p.y >= f.y - slop, p.y <= f.maxY + slop else { return nil }
        func axis(_ near: NavDirection, _ far: NavDirection, _ origin: Double, _ size: Double, _ point: Double) -> Axis? {
            let low = abs(point - origin), high = abs(point - origin - size)
            guard min(low, high) <= slop else { return nil }
            return Axis(edge: low < high ? near : far, start: size, down: point, size: size,
                        lastMotion: down.time, pointerAtMotion: point)
        }
        horizontal = axis(.west, .east, f.x, f.w, p.x)
        vertical = axis(.north, .south, f.y, f.h, p.y)
        guard horizontal != nil || vertical != nil else { return nil }
        self.id = id; self.owner = owner; self.generation = generation
        self.space = space; self.display = display; self.epoch = epoch; self.topology = topology
        topologyRevision = world.at(path: "topology_revision")
        before = f; frame = f
    }

    func matches(_ world: JSONValue) -> Bool {
        guard world.at(path: "topology_revision") == topologyRevision,
              world.at(path: "observer_epoch") == epoch, world.at(path: "topology") == topology,
              world.at(path: "mode") == .string("default"),
              let row = world.at(path: "windows")?.arrayValue?.window(id) else { return false }
        return row.isLiveEnabledWindow && row.at(path: "pid") == .int(owner)
            && row.at(path: "window_generation") == .int(generation)
            && row.at(path: "display_id") == display && row.at(path: "space_key") == .string(space)
    }

    func readFrame() -> Frame? {
        guard let number = CGWindowID(exactly: id),
              let row = try? projectionNamedWindowDescription(windowID: number).get(),
              (row[kCGWindowOwnerPID as String] as? NSNumber)?.int64Value == owner,
              (try? projectionWindowOnscreen(row[kCGWindowIsOnscreen as String]).get()) == true,
              let bounds = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 0, rect.height > 0 else { return nil }
        return Frame(x: rect.minX, y: rect.minY, w: rect.width, h: rect.height)
    }

    /// Reject translations, zooms, and resizing from an edge other than the hit.
    mutating func observe(_ f: Frame, event: ResizePointer) -> Bool {
        let dx = f.x - before.x, dy = f.y - before.y
        let right = f.maxX - before.maxX, bottom = f.maxY - before.maxY
        guard (horizontal?.edge == .west || abs(dx) <= 2),
              (horizontal?.edge == .east || abs(right) <= 2),
              (vertical?.edge == .north || abs(dy) <= 2),
              (vertical?.edge == .south || abs(bottom) <= 2) else { return false }
        frameChanged = frame != f
        frame = f
        released = event.phase == .up
        let calibrate = released && event.learn
        horizontal?.sample(size: f.w, pointer: event.point.x, time: event.time, released: calibrate)
        vertical?.sample(size: f.h, pointer: event.point.y, time: event.time, released: calibrate)
        return true
    }

    /// One smaller native window disproves an app-wide floor even if another
    /// window is larger. Ordinary release never creates a new minimum.
    func minimums(_ store: JSONValue, app: String) -> JSONValue {
        var table = store.objectValue ?? [:]
        var axes = table[app]?.objectValue ?? [:]
        for (key, axis) in [("w", horizontal), ("h", vertical)] {
            guard let axis, axis.moved else { continue }
            if axis.confirmed { axes[key] = .int(Int64(axis.size.rounded())) }
            else if let old = axes[key]?.numberValue, axis.size < old - 1 { axes.removeValue(forKey: key) }
        }
        if axes.isEmpty { table.removeValue(forKey: app) } else { table[app] = .object(axes) }
        return .object(table)
    }

    /// Translate the grabbed faces to absolute observed positions. Repeated
    /// samples and a reversal therefore never accumulate rounding drift.
    func layout(_ initial: JSONValue, topology: JSONValue) -> JSONValue? {
        var result = initial
        for axis in [horizontal, vertical].compactMap({ $0 }) where axis.moved {
            guard let cell = Arrangement.allocatedCells(result, topo: topology).topped(by: id) else { return nil }
            let tile = cell.frame.roundedEdges()
            let distance: Double
            switch axis.edge {
            case .west: distance = frame.x - tile.x
            case .east: distance = frame.maxX - tile.maxX
            case .north: distance = frame.y - tile.y
            case .south: distance = frame.maxY - tile.maxY
            }
            if abs(distance) < 0.5 { continue }
            let x = axis.edge == .west || axis.edge == .east
            let direction: NavDirection = x ? (distance < 0 ? .west : .east) : (distance < 0 ? .north : .south)
            guard let resized = ResidentPlanner.resize(arrangement: result, topology: topology, sourceID: id,
                direction: direction, step: abs(distance), grabbedEdge: axis.edge) else { return nil }
            result = resized
        }
        return result
    }
}

/// The single event-tap producer reserves a terminal slot at mouse-down.
/// Saturation skips whole gestures or motion, never an admitted button-up.
final class ResizeAdmission: @unchecked Sendable {
    // Only the tap increments these counters. The controller can only
    // decrement them, so checking capacity before incrementing is safe.
    // A stopped tap may leave a gesture without a terminal event.
    private let gestures = ResidentAtomic<Int>(0)
    private let motion = ResidentAtomic<Int>(0)
    private var open = false // producer only

    func admit(_ phase: ResizePointer.Phase) -> Bool {
        switch phase {
        case .down:
            guard !open, gestures.load(ordering: .acquiring) < 3 else { return false }
            gestures.wrappingAdd(1, ordering: .acquiringAndReleasing)
            open = true
            return true
        case .drag:
            guard open, motion.load(ordering: .acquiring) < 2 else { return false }
            motion.wrappingAdd(1, ordering: .acquiringAndReleasing)
            return true
        case .up, .cancel:
            defer { open = false }
            return open
        }
    }

    func finished(_ phase: ResizePointer.Phase) {
        switch phase {
        case .down: break
        case .drag: motion.wrappingAdd(-1, ordering: .acquiringAndReleasing)
        case .up, .cancel: gestures.wrappingAdd(-1, ordering: .acquiringAndReleasing)
        }
    }
}
