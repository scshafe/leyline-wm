// Which visible windows a full read could not read, and when repeated evidence lets
// the read finish without them. Pure accounting: TargetedProjectionSnapshot feeds it
// on the observation lane and asks which window IDs the next read may leave out.
import Foundation
import LeylineModel

/// @canonical projection_unreadable_window -- repeated attributable failure
/// permits a read to finish without the exact failed window. Its ID accompanies
/// that observation so the planner can preserve any saved tile until recovery.
/// A successful full read re-admits the window without a separate probe.
struct ProjectionUnreadableWindows: Sendable {
    struct Entry: Equatable, Sendable {
        let pid: pid_t
        let app: String
        let reason: String
    }

    static let readLimit = 3
    /// The E1 bound of the convergence contract: an application that is only slow to
    /// publish a new window is read again for this long before the window is left out.
    static let graceNanos: UInt64 = 5_000_000_000
    static let capacity = 64
    static let readOnceCapacity = 4096

    private struct Record: Sendable { let pid: pid_t; var reads: Int; let firstNanos: UInt64 }
    private var records: [Int64: Record] = [:]
    private(set) var aside: [Int64: Entry] = [:]
    private var readOnce: Set<Int64> = []
    let graceNanos: UInt64

    init(graceNanos: UInt64 = ProjectionUnreadableWindows.graceNanos) { self.graceNanos = graceNanos }

    /// Window IDs the next full read may finish without.
    var tolerated: Set<Int64> { Set(aside.keys) }

    func wasRead(_ id: Int64) -> Bool { readOnce.contains(id) }

    /// The window has a count against it or is being left out.
    func tracks(_ id: Int64) -> Bool { records[id] != nil || aside[id] != nil }
    var tracked: Set<Int64> { Set(records.keys).union(aside.keys) }

    /// A read produced a row for this window, so it is no longer unreadable. A row
    /// that has held a tile needs protection against an empty partial layout.
    mutating func read(_ id: Int64, holdsTile: Bool) {
        records.removeValue(forKey: id)
        aside.removeValue(forKey: id)
        if holdsTile { readOnce.insert(id) }
    }

    /// Bound the protected set. Only an ID with no row and no handle is forgotten,
    /// smallest first: window IDs only grow, so the smallest is the oldest and the
    /// likeliest to be gone. A window that is still known keeps its protection even
    /// past the capacity.
    mutating func trim(live: Set<Int64>) {
        guard readOnce.count > Self.readOnceCapacity else { return }
        for id in readOnce.subtracting(live).sorted().prefix(readOnce.count - Self.readOnceCapacity) { readOnce.remove(id) }
    }

    /// A full read failed and named these windows. Returns true when a window was
    /// newly left out, so the caller reads again at once. A read can fail before it
    /// reaches a window, so a window it did not name was not shown readable: only a
    /// row for the window, or the window being gone, clears a count.
    mutating func failed(_ blamed: [Int64: Entry], now: UInt64) -> Bool {
        let candidates = blamed.filter { $0.key > 0 && $0.value.pid > 0 && aside[$0.key] == nil }
        var promoted = false
        for (id, entry) in candidates.sorted(by: { $0.key < $1.key }) {
            // A full table drops the oldest count this read did not name: the one
            // likeliest to belong to a window that closed without a notification.
            // With every count still named, the new window waits its turn.
            if records[id] == nil, records.count >= Self.capacity {
                guard let stale = records.filter({ blamed[$0.key] == nil })
                    .min(by: { ($0.value.firstNanos, $0.key) < ($1.value.firstNanos, $1.key) }) else { continue }
                records.removeValue(forKey: stale.key)
            }
            var record = records[id].flatMap { $0.pid == entry.pid ? $0 : nil }
                ?? Record(pid: entry.pid, reads: 0, firstNanos: now)
            record.reads += 1
            if record.reads >= Self.readLimit, now >= record.firstNanos, now - record.firstNanos >= graceNanos,
               aside.count < Self.capacity {
                records.removeValue(forKey: id)
                aside[id] = entry
                promoted = true
            } else {
                records[id] = record
            }
        }
        return promoted
    }

    /// A full read completed. `gone` are tracked windows that are on no Space any
    /// more: they closed, and their records end. A window that is merely off the
    /// visible set (another Space, a hidden application) keeps its record, so the
    /// desktop does not wait for it again each time it comes back.
    mutating func completed(gone: Set<Int64>) {
        records = records.filter { !gone.contains($0.key) }
        aside = aside.filter { !gone.contains($0.key) }
    }

    /// The window is gone; its ID may be reused by a different window.
    mutating func forget(_ id: Int64) {
        records.removeValue(forKey: id)
        aside.removeValue(forKey: id)
        readOnce.remove(id)
    }

    mutating func ownerTerminated(_ pid: pid_t) {
        aside = aside.filter { $0.value.pid != pid }
        records = records.filter { $0.value.pid != pid }
    }

    /// An operator start tries everything again. What was read once stays protected.
    mutating func clear() {
        records.removeAll()
        aside.removeAll()
    }

    /// The windows left out, for the published observation, in window-ID order.
    var published: [JSONValue] {
        aside.sorted { $0.key < $1.key }.map { id, entry in
            .object(["window_id": .int(id), "pid": .int(Int64(entry.pid)), "app": .string(entry.app),
                     "reason": .string(entry.reason)])
        }
    }

    var pending: JSONValue {
        .object(JSONObject(unordered: Dictionary(uniqueKeysWithValues: records.map {
            (String($0.key), JSONValue.object(["reads": .int(Int64($0.value.reads)),
                "first_uptime_ns": .int(Int64(clamping: $0.value.firstNanos))]))
        })))
    }
}
