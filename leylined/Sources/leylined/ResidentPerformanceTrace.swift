import Foundation
import LeylineModel

/// @canonical resident_performance_trace -- bounded, monotonic runtime facts.
/// No filesystem, AX, AppKit or observer work is performed by recording. A
/// collector must preserve gaps and supply its own independent visual evidence.
final class ResidentPerformanceTrace: @unchecked Sendable {
    static let shared = ResidentPerformanceTrace()
    static let capacity = 4_096
    private let lock = NSLock()
    private var events: [JSONValue] = []
    private var sequence: UInt64 = 0
    private var dropped: UInt64 = 0
    private let contendedDrops = ResidentAtomic<UInt64>(0)

    func record(_ kind: String, fields: JSONObject = [:], timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds,
                nonblocking: Bool = false) {
        guard !kind.isEmpty, timestamp > 0 else { return }
        if nonblocking {
            guard lock.try() else { contendedDrops.wrappingAdd(1, ordering: .relaxed); return }
        } else { lock.lock() }
        defer { lock.unlock() }
        sequence &+= 1
        var event = fields
        event["kind"] = .string(kind)
        event["sequence"] = .int(Int64(clamping: sequence))
        event["uptime_ns"] = .int(Int64(clamping: timestamp))
        event["provenance"] = .string("resident_monotonic_observation")
        if events.count < Self.capacity { events.append(.object(event)) }
        else {
            events[Int(dropped % UInt64(Self.capacity))] = .object(event)
            dropped &+= 1
        }
    }

    func snapshot(from sequence: UInt64 = 0, limit: Int = 128) -> JSONValue {
        lock.lock(); defer { lock.unlock() }
        let oldest = dropped + 1
        let start = max(oldest, min(sequence, self.sequence) + 1)
        let end = min(self.sequence + 1, start + UInt64(max(1, min(limit, 128))))
        let selected = (start..<end).map { events[Int(($0 - 1) % UInt64(Self.capacity))] }
        return .object(["schema": .string("leyline/native-performance-trace/v1"),
            "events": .array(Array(selected)), "last_sequence": .int(Int64(clamping: self.sequence)),
            "oldest_sequence": events.isEmpty ? .null : .int(Int64(clamping: oldest)),
            "dropped_events": .int(Int64(clamping: dropped + contendedDrops.load(ordering: .acquiring))),
            "visible_evidence": .bool(false)])
    }
}

/// Successful actions only. Cache percentiles per action so unrelated
/// world revisions can reuse them. No keys, applications, titles or window IDs are retained.
struct InteractionLatency: Sendable {
    private var times: [String: [UInt64]] = [:]
    private var cached: JSONObject = [:]
    var summary: JSONValue { .object(cached) }
    mutating func record(origin: String, receipt: UInt64, end: UInt64) {
        guard origin == "input" || origin == "pointer", receipt > 0, end >= receipt else { return }
        if times[origin]?.count == 128 { times[origin]?.removeFirst() }
        times[origin, default: []].append(end - receipt)
        let values = times[origin, default: []].sorted()
        func percentile(_ p: Int) -> JSONValue {
            .double(Double(values[(values.count * p - 1) / 100]) / 1_000_000)
        }
        cached[origin] = .object(["count": .int(Int64(values.count)), "p50": percentile(50), "p95": percentile(95)])
    }
}
