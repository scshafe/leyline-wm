import Foundation
import LeylineModel

/// Separate from the high-frequency performance trace. Only recovery facts
/// go to disk. Neither the command authority nor the tap waits on the writer.
final class ResidentRecoveryLog: @unchecked Sendable {
    private let directory: String
    private let queue = DispatchQueue(label: "leylined.recovery.records", qos: .utility)
    private let slots = DispatchSemaphore(value: 128)
    private let lock = NSLock()
    private var lastStatus = "Stopped"
    private var waitStart: UInt64?
    private var recordedWait = false
    private var lastRevision: UInt64?
    private var sequence: Int64 = 0
    private var warned = false
    init(root: String) { directory = ResidentLayout.state(root: root) + "/recovery" }

    func observe(_ snapshot: CoreCommittedSnapshot, retry: JSONValue, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        let world = snapshot.world
        let status = world.at(path: "resident_status")?.stringValue ?? "Starting"
        let waiting = status == "Starting" || retry.at(path: "cause")?.stringValue != nil
        lock.lock(); defer { lock.unlock() }
        let before = lastStatus
        let fresh = lastRevision != snapshot.revision
        if let lastRevision, snapshot.revision < lastRevision { return }
        lastStatus = status
        lastRevision = snapshot.revision
        if !waiting { waitStart = nil; recordedWait = false }
        if waiting && waitStart == nil { waitStart = now }
        let longWait = !recordedWait && now >= (waitStart ?? now) && now - (waitStart ?? now) >= 5_000_000_000
        if longWait { recordedWait = true }
        let result = world.at(path: "last_result")
        let failed = fresh && world.worldEvent == "action_result" && result?.at(path: "action_id") == .string("world.reconcile")
            && result?.at(path: "status") != .string("accepted")
            && !(result?.at(path: "status") == .string("noop") && result?.at(path: "reason") == .string("layout_unchanged"))
        let entered = status == "Recovery needed" && before != status
        guard entered || failed || longWait else { return }
        guard slots.wait(timeout: .now()) == .success else {
            ResidentPerformanceTrace.shared.record("recovery_record_overflow")
            return
        }
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        queue.async { [self] in
            defer { slots.signal() }
            var reasons: [JSONValue] = []
            for reason in [failed ? result?.at(path: "reason")?.stringValue : nil,
                           world.at(path: "resident_unavailable_reason")?.stringValue,
                           retry.at(path: "cause")?.stringValue, world.at(path: "recovery_reason")?.stringValue,
                           world.worldIncompleteCause, world.at(path: "observation.failure_code")?.stringValue] {
                if let reason, !reasons.contains(.string(reason)) { reasons.append(.string(reason)) }
            }
            func project(_ field: String, _ keys: [String]) -> JSONValue {
                .array((world.at(path: field)?.arrayValue ?? []).map { row in
                    var value = JSONObject()
                    for key in keys { value[key] = row.at(path: key) }
                    return .object(value)
                })
            }
            let entry: JSONValue = .object(["epoch_ms": .int(timestamp), "revision": .int(Int64(clamping: snapshot.revision)),
                "before": .string(before), "after": .string(status), "recovery_needed": .bool(entered),
                "unverified_pass": .bool(failed), "wait_over_five_seconds": .bool(longWait),
                "reasons": .array(reasons), "retry_count": retry.at(path: "attempts_since_settled") ?? .int(0),
                "displays": project("topology", ["display_id", "frame", "usable_frame", "usable_frame_known"]),
                "spaces": project("space_contexts", ["display_id", "space_key", "space_uuid", "space_enabled"]),
                "isolated_displays": world.at(path: "observation.isolated_display_ids") ?? .array([]),
                "isolation": project("observation.isolation_failures", ["pid", "display_id", "reason"])])
            do { try append(entry) }
            catch {
                if !warned { FileHandle.standardError.write(Data("leylined: recovery record unavailable\n".utf8)); warned = true }
            }
        }
    }

    private func append(_ entry: JSONValue) throws {
        let dir = try ResidentPrivateFiles.openDirectory(at: directory, create: true)
        defer { close(dir) }
        if sequence == 0 {
            // Pick up the ring after a relaunch using the newest completed write.
            var newest = timespec()
            for i in 0..<128 {
                var facts = stat()
                guard fstatat(dir, "recovery-\(i).json", &facts, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                let t = facts.st_mtimespec
                if (t.tv_sec, t.tv_nsec) > (newest.tv_sec, newest.tv_nsec) {
                    newest = t; sequence = Int64(i + 1)
                }
            }
        }
        let name = "recovery-\(sequence % 128).json"
        let tmp = ".pending-\(UUID().uuidString)"
        let fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd); unlinkat(dir, tmp, 0) }
        let bytes = Data((entry.canonical() + "\n").utf8)
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw CocoaError(.fileWriteUnknown) }
                offset += count
            }
        }
        guard renameat(dir, tmp, dir, name) == 0 else { throw CocoaError(.fileWriteUnknown) }
        sequence += 1
    }

    #if LEYLINE_BUILD_TESTS
    func flush() { queue.sync {} }
    #endif
}
