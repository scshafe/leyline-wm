import Foundation
import LeylineModel

/// Frozen expected rectangles cover stroke, shared spacing and OS canvas policy.
func runBorderSpacingScenarios(test: inout SelfTest) {
    let path = SelfTestFixtures.path("projection/border-spacing.json")
    guard let data = FileManager.default.contents(atPath: path), let fixture = try? JSONValue.parse(data),
          let cases = fixture.at(path: "cases")?.arrayValue, cases.count == 5,
          let screens = fixture.at(path: "screens")?.arrayValue, screens.count == 4 else {
        test.check(false, "border-spacing/independent-fixture-load"); return
    }
    test.check(BorderPalette.thickness == 1
        && BorderGeometry(store: .object(BorderPalette.configurationDefaults)) == .defaults
        && BorderGeometry(store: .object(["width": .int(7), "global_gutter_width": .int(6)])) == .defaults,
        "border-spacing/absent-and-legacy-settings-preserve-one-point-layout")
    for field in BorderGeometry.Field.allCases {
        for bad in [JSONValue.double(1.25), .int(-1), .int(Int64(field.range.upperBound + 1)), .bool(true), .null] {
            test.check(BorderGeometry(store: .object([field.rawValue: bad])) == nil, "border-spacing/reject-invalid-\(field.rawValue)")
        }
    }
    let display = Frame(x: 0, y: 0, w: 1920, h: 1243)
    for (width, gap, margin) in [(1,1,1), (2,12,12), (4,2,0), (0,10,6), (2,0,12), (3,13,5), (12,64,64)] {
        let store: JSONValue = .object(["border_thickness": .int(Int64(width)), "window_gap": .int(Int64(gap)),
                                        "screen_edge_gap": .int(Int64(margin))])
        guard let geometry = BorderGeometry(store: store), var topo = cases[0].at(path: "topology")?.objectValue else {
            test.check(false, "border-spacing/decode"); continue
        }
        topo = topo.merging(geometry.spacing.objectValue!)
        let usable = Frame(x: 0, y: 38, w: 1920, h: 1205)
        let resized = Arrangement.transformedOwnerBag(cases[0].at(path: "arrangement")!, from: usable,
            to: Geometry.inset(usable, by: Double(margin))!)
        let bridge = Arrangement.bridgeArrangementNative(store: resized, topo: .object(topo))
        let targets = Arrangement.arrangementTargetsRec(bridge: bridge, topo: .object(topo))
        guard let left = Frame.from(targets.at(path: "1.frame"))?.roundedEdges(),
              let right = Frame.from(targets.at(path: "2.frame"))?.roundedEdges() else {
            test.check(false, "border-spacing/allocated-pair"); continue
        }
        let outside = geometry.envelope(for: left, on: usable)
        test.check(right.x - left.maxX == Double(gap) && left.x == Double(margin) && right.maxX == display.w - Double(margin)
            && left.y == 38 + Double(margin) && outside.x == Double(max(0, margin - width))
            && outside.maxX - left.maxX == Double(min(width, gap)),
            "border-spacing/independent-\(width)-\(gap)-\(margin)")
    }
    for scenario in cases {
        let width = scenario.at(path: "width")!.intValue!
        let topology = scenario.at(path: "topology")!
        let bridge = Arrangement.bridgeArrangementNative(store: scenario.at(path: "arrangement")!, topo: topology)
        let targets = Arrangement.arrangementTargetsRec(bridge: bridge, topo: topology)
        let left = Frame.from(targets.at(path: "1.frame")), right = Frame.from(targets.at(path: "2.frame"))
        test.check(left == Frame.from(scenario.at(path: "expected_left")) && right == Frame.from(scenario.at(path: "expected_right")),
            "border-spacing/width-\(width)-outer-reservation-and-single-shared-gutter")
        if width == Int64(BorderPalette.thickness), let left, let right {
            let thickness = Double(BorderPalette.thickness)
            test.check(BorderRing(windowId: 1, frame: left, role: .focus).envelope(thickness: thickness)
                == Frame.from(scenario.at(path: "expected_outer_left"))
                && BorderRing(windowId: 2, frame: right, role: .focus).envelope(thickness: thickness)
                == Frame.from(scenario.at(path: "expected_outer_right"))
                && right.x - left.maxX == thickness,
                "border-spacing/width-\(width)-actual-render-envelope-fills-display-and-shared-buffer")
        }
    }
    let nested = fixture.at(path: "nested")!
    let rounding = fixture.at(path: "edge_rounding")!
    let aligned = Frame.from(rounding.at(path: "frame"))!.roundedEdges()
    test.check(aligned == Frame.from(rounding.at(path: "expected"))
        && aligned.maxY + rounding.at(path: "border_width")!.numberValue! == rounding.at(path: "expected_bottom")!.numberValue!,
        "border-spacing/last-tile-rounds-shared-edges-without-clipping-bottom-stroke")
    let negative = fixture.at(path: "negative_edge_rounding")!
    let negativeLeft = Frame.from(negative.at(path: "left"))!.roundedEdges()
    let negativeRight = Frame.from(negative.at(path: "right"))!.roundedEdges()
    test.check(negativeLeft == Frame.from(negative.at(path: "expected_left"))
        && negativeRight == Frame.from(negative.at(path: "expected_right"))
        && negativeRight.x - negativeLeft.maxX == negative.at(path: "expected_gap")!.numberValue!,
        "border-spacing/negative-monitor-rounding-preserves-one-shared-border-width")
    let bridge = Arrangement.bridgeArrangementNative(store: nested.at(path: "arrangement")!, topo: nested.at(path: "topology")!)
    let targets = Arrangement.arrangementTargetsRec(bridge: bridge, topo: nested.at(path: "topology")!)
    test.check((nested.at(path: "expected_frames")!.objectValue!).allSatisfy { id, expected in
        Frame.from(targets.at(path: "\(id).frame")) == Frame.from(expected)
    }, "border-spacing/nested-edge-is-not-reserved-twice")
    var independent = nested.at(path: "topology")!.objectValue!
    independent["gap"] = .int(12)
    let updated = Arrangement.bridgeArrangementNative(store: nested.at(path: "arrangement")!, topo: .object(independent))
    let tiles = Arrangement.arrangementTargetsRec(bridge: updated, topo: .object(independent))
    if let top = Frame.from(tiles.at(path: "1.frame")), let bottom = Frame.from(tiles.at(path: "3.frame")),
       let right = Frame.from(tiles.at(path: "2.frame")) {
        test.check(top.x == 8 && top.y == 46 && bottom.y - top.maxY == 12 && right.x - top.maxX == 12
            && right.x - bottom.maxX == 12, "border-spacing/nested-independent-gap-reserved-once")
    } else { test.check(false, "border-spacing/nested-independent-allocation") }
    for scenario in screens {
        let actual = coreTilingDisplayFrame(screen: Frame.from(scenario.at(path: "screen"))!,
            visible: Frame.from(scenario.at(path: "visible"))!, safeAreaTop: scenario.at(path: "safe_top")!.numberValue!,
            primaryHeight: scenario.at(path: "primary_height")!.numberValue!)
        test.check(actual == Frame.from(scenario.at(path: "expected")),
            "border-spacing/\(scenario.requiredString("name"))-fills-display-below-menu-and-notch")
    }
}
