import Foundation
import LeylineModel

/// Scope belongs to the world the pass planned, even if its result arrives
/// after a Space switch. No old command, target or plan is replayed.
struct ResidentLayoutPass: Sendable {
    let spaces: Set<String>
    let requestID: String
    let reason: String?

    static func visible(_ world: JSONValue) -> Set<String> {
        Set((world.at(path: "space_contexts")?.arrayValue ?? []).compactMap { row in
            guard row.at(path: "space_visible") == .bool(true), row.at(path: "space_enabled") == .bool(true),
                  row.at(path: "space_identity_available") == .bool(true), !ResidentSpaceKind.isNonDesktop(row),
                  let key = row.at(path: "space_key")?.stringValue, !key.isEmpty else { return nil }
            return key
        })
    }

    /// Called once inside the publication transition. Concurrent completions
    /// cannot replace another Space's mark with a stale copy of the map.
    func updating(_ previous: JSONValue?) -> JSONValue {
        var pending = previous?.at(path: "spaces")?.objectValue ?? [:]
        if let reason {
            let failure: JSONObject = ["reason": .string(reason), "request_id": .string(requestID)]
            // Missing Space identity is a desktop read failure, not a made-up
            // Space. A later verified layout retires this unscoped wait.
            if spaces.isEmpty { return .object(failure.merging(["spaces": .object(pending), "unscoped": .bool(true)])) }
            for key in spaces { pending[key] = .object(failure) }
        } else {
            for key in spaces { pending[key] = nil }
        }
        guard let key = pending.keys.sorted().first, let entry = pending[key]?.objectValue else { return .null }
        return .object(entry.merging(["spaces": .object(pending)]))
    }

    static func pendingReason(_ world: JSONValue) -> String? {
        guard let mark = world.at(path: "layout_unsettled") else { return nil }
        guard mark.at(path: "unscoped") != .bool(true), let pending = mark.at(path: "spaces")?.objectValue else {
            return mark.at(path: "reason")?.stringValue
        }
        for key in visible(world).sorted() {
            if let reason = pending[key]?.at(path: "reason")?.stringValue { return reason }
        }
        return nil
    }
}
