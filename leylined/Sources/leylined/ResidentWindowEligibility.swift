import LeylineModel

/// Observation owns AX eligibility. Apply learned shape constraints at the
/// publication boundary so focus, borders, controls and commands all see
/// the same row. Standalone model plans use the same projection.
struct ResidentWindowEligibility {
    let excluded: Set<String>
    init?(_ state: JSONValue) {
        let store = state.at(path: "fixed_aspect_apps") ?? .array([])
        guard ResidentPlanner.validFixedAspectStore(store) else { return nil }
        excluded = Set((store.arrayValue ?? []).compactMap(\.stringValue))
    }

    func project(_ window: JSONValue) -> JSONValue {
        guard let key = Minsize.winApp(window), excluded.contains(key),
              var row = window.objectValue else { return window }
        row["eligible"] = .bool(false)
        row["managed"] = .bool(false)
        row["fixed_aspect"] = .bool(true)
        return .object(row)
    }

    func apply(to world: inout JSONObject) {
        guard !excluded.isEmpty, let windows = world["windows"]?.arrayValue else { return }
        let rows = windows.map(project)
        world["windows"] = .array(rows)
        if var focus = world["focus"]?.objectValue, let id = focus["window_id"]?.intValue,
           rows.contains(where: { $0.at(path: "window_id")?.intValue == id && $0.at(path: "fixed_aspect") == .bool(true) }) {
            focus["eligible"] = .bool(false)
            focus["managed"] = .bool(false)
            world["focus"] = .object(focus)
        }
    }
}
