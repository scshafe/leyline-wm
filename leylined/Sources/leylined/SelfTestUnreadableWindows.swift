// Hermetic checks for the unreadable-window accounting. No AX, no window server.
import Foundation
import LeylineModel

func runProjectionUnreadableWindowScenarios(test: inout SelfTest) {
    let second: UInt64 = 1_000_000_000
    let panel = ProjectionUnreadableWindows.Entry(pid: 700, app: "Browser", reason: "world_visible_window_set_incomplete")
    let sheet = ProjectionUnreadableWindows.Entry(pid: 701, app: "Editor", reason: "ax_attribute_read_failed:AXMinimized:-25205")

    var slow = ProjectionUnreadableWindows()
    let early = [slow.failed([9: panel], now: 0), slow.failed([9: panel], now: second), slow.failed([9: panel], now: 4 * second)]
    test.check(early == [false, false, false] && slow.tolerated.isEmpty && slow.pending.at(path: "9.reads")?.intValue == 3,
        "unreadable-windows/three-failed-reads-inside-the-grace-leave-nothing-out")
    test.check(slow.failed([9: panel], now: 5 * second) && slow.tolerated == [9] && slow.aside[9] == panel
        && slow.pending.objectValue?.isEmpty == true,
        "unreadable-windows/a-window-no-read-ever-produced-is-left-out-after-the-grace")

    var twice = ProjectionUnreadableWindows(graceNanos: 0)
    test.check(!twice.failed([9: panel], now: 0) && !twice.failed([9: panel], now: 1) && twice.failed([9: panel], now: 2),
        "unreadable-windows/the-read-count-applies-even-with-no-grace")

    var known = ProjectionUnreadableWindows(graceNanos: 0)
    known.read(9, holdsTile: true)
    let refused = (0..<6).map { known.failed([9: panel], now: UInt64($0)) }
    test.check(refused == [false, false, true, false, false, false] && known.tolerated == [9] && known.wasRead(9)
        && known.pending.objectValue?.isEmpty == true,
        "unreadable-windows/an-isolated-prior-tile-keeps-its-history")
    var differentOwner = ProjectionUnreadableWindows(graceNanos: 0)
    _ = differentOwner.failed([9: panel], now: 0)
    _ = differentOwner.failed([9: panel], now: 1)
    test.check(!differentOwner.failed([9: sheet], now: 2) && differentOwner.pending.at(path: "9.reads") == .int(1),
        "unreadable-windows/a-different-owner-never-inherits-a-failure-count")

    var unnamed = ProjectionUnreadableWindows(graceNanos: 0)
    _ = unnamed.failed([9: panel], now: 0); _ = unnamed.failed([9: panel], now: 1)
    let silent = unnamed.failed([:], now: 2)
    test.check(!silent && unnamed.pending.at(path: "9.reads")?.intValue == 2 && unnamed.failed([9: panel], now: 3),
        "unreadable-windows/a-failure-that-names-no-window-neither-counts-nor-clears")

    // A read that completed without the window (it is on another Space) keeps the
    // count; only the window being gone ends it.
    var interrupted = ProjectionUnreadableWindows(graceNanos: 0)
    _ = interrupted.failed([9: panel], now: 0); _ = interrupted.failed([9: panel], now: 1)
    interrupted.completed(gone: [])
    let carried = interrupted.pending.at(path: "9.reads")?.intValue == 2 && interrupted.tracks(9) && interrupted.tracked == [9]
    var closed = interrupted
    closed.completed(gone: [9])
    test.check(carried && interrupted.failed([9: panel], now: 2) && !closed.tracks(9) && !closed.failed([9: panel], now: 2),
        "unreadable-windows/a-count-survives-a-read-that-did-not-see-the-window-and-ends-when-the-window-is-gone")

    var two = ProjectionUnreadableWindows(graceNanos: 0)
    _ = two.failed([9: panel], now: 0); _ = two.failed([9: panel, 12: sheet], now: 1)
    let first = two.failed([9: panel, 12: sheet], now: 2), firstSet = two.tolerated
    let next = two.failed([12: sheet], now: 3)
    test.check(first && firstSet == [9] && next && two.tolerated == [9, 12]
        && two.published.compactMap { $0.at(path: "window_id")?.intValue } == [9, 12]
        && two.published.first?.at(path: "app")?.stringValue == "Browser"
        && two.published.last?.at(path: "reason")?.stringValue == sheet.reason,
        "unreadable-windows/each-window-is-counted-on-its-own-and-published-in-order")

    var healed = ProjectionUnreadableWindows(graceNanos: 0)
    for now in 0..<3 { _ = healed.failed([9: panel, 12: sheet], now: UInt64(now)) }
    healed.completed(gone: [])
    let kept = healed.tolerated
    healed.read(12, holdsTile: true)
    let afterRead = healed.tolerated, protected = healed.wasRead(12)
    healed.completed(gone: [9])
    var dialog = ProjectionUnreadableWindows(graceNanos: 0)
    for now in 0..<3 { _ = dialog.failed([9: panel], now: UInt64(now)) }
    dialog.read(9, holdsTile: false)
    test.check(kept == [9, 12] && afterRead == [9] && protected && healed.tolerated.isEmpty && healed.wasRead(12)
        && dialog.tolerated.isEmpty && !dialog.wasRead(9),
        "unreadable-windows/an-entry-ends-when-the-window-is-read-or-gone-and-only-a-tileable-row-is-protected")

    var ended = ProjectionUnreadableWindows(graceNanos: 0)
    for now in 0..<3 { _ = ended.failed([9: panel, 12: sheet], now: UInt64(now)) }
    ended.ownerTerminated(700)
    let afterQuit = ended.tolerated
    ended.read(5, holdsTile: true); ended.clear()
    test.check(afterQuit == [12] && ended.tolerated.isEmpty && ended.wasRead(5),
        "unreadable-windows/an-application-quit-ends-its-entries-and-an-operator-start-ends-all-but-keeps-what-was-read")

    var reused = ProjectionUnreadableWindows(graceNanos: 0)
    reused.read(9, holdsTile: true); reused.forget(9)
    _ = reused.failed([9: panel], now: 0); _ = reused.failed([9: panel], now: 1)
    test.check(!reused.wasRead(9) && reused.failed([9: panel], now: 2),
        "unreadable-windows/a-destroyed-window-id-is-a-new-window-when-it-appears-again")

    // Past the capacity only IDs with no row and no handle are forgotten, oldest
    // first. The oldest window still open keeps its protection.
    var absent = ProjectionUnreadableWindows(graceNanos: 0)
    let last = Int64(ProjectionUnreadableWindows.readOnceCapacity + 5)
    for id in 5...last { absent.read(id, holdsTile: true) }
    absent.completed(gone: [])
    absent.trim(live: [5, 7])
    let everyLive = Set(5...last)
    var crowdedLive = absent
    for id in (last + 1)...(last + 10) { crowdedLive.read(id, holdsTile: true) }
    crowdedLive.trim(live: everyLive.union(Set((last + 1)...(last + 10))))
    test.check(absent.wasRead(5) && !absent.wasRead(6) && absent.wasRead(7) && absent.wasRead(8)
        && absent.wasRead(last) && crowdedLive.wasRead(5) && crowdedLive.wasRead(last + 10),
        "unreadable-windows/only-windows-no-longer-known-lose-their-protection-and-the-oldest-go-first")

    var crowded = ProjectionUnreadableWindows(graceNanos: 0)
    var blamed: [Int64: ProjectionUnreadableWindows.Entry] = [:]
    for id in 1...Int64(ProjectionUnreadableWindows.capacity + 8) { blamed[id] = panel }
    for now in 0..<3 { _ = crowded.failed(blamed, now: UInt64(now)) }
    // A full table of counts for windows that closed without a notification does
    // not stop a new window from being counted.
    var stale = ProjectionUnreadableWindows(graceNanos: 0)
    var dead: [Int64: ProjectionUnreadableWindows.Entry] = [:]
    for id in 1...Int64(ProjectionUnreadableWindows.capacity) { dead[id] = panel }
    _ = stale.failed(dead, now: 0)
    let fresh = [stale.failed([900: sheet], now: 10), stale.failed([900: sheet], now: 11), stale.failed([900: sheet], now: 12)]
    test.check(crowded.tolerated.count == ProjectionUnreadableWindows.capacity
        && fresh == [false, false, true] && stale.tolerated == [900],
        "unreadable-windows/the-records-are-bounded-and-a-full-table-still-counts-a-new-window")
}
