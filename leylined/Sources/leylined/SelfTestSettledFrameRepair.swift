import Foundation
import LeylineModel

func runSettledFrameRepairScenarios(test: inout SelfTest) {
    let full = Frame(x: -292, y: -1049, w: 959, h: 1048)
    let island = Frame(x: -281, y: -1038, w: 942, h: 1026)
    let refused = Frame(x: full.x, y: full.y, w: island.w, h: full.h)
    test.check(residentShrinkBridge(before: full, observed: refused, target: island) == CGSize(width: 942, height: 1025),
        "settled-frame-repair/upper-display-refused-shrink-approaches-from-inside")
    test.check(residentShrinkBridge(before: full, observed: island, target: island) == nil
        && residentShrinkBridge(before: full, observed: full, target: island) == nil
        && residentShrinkBridge(before: full, observed: Frame(x: full.x, y: full.y, w: 942, h: 1030), target: island) == nil,
        "settled-frame-repair/no-bridge-for-landed-or-partially-clamped-size")
    let main = Frame(x: 1, y: 31, w: 959, h: 1048)
    test.check(residentShrinkBridge(before: main, observed: main, target: Frame(x: 1, y: 31, w: 959, h: 1026)) == nil
        && residentShrinkBridge(before: full, observed: refused, target: Frame(x: -281, y: -1038, w: 942, h: 1025)) == nil,
        "settled-frame-repair/no-bridge-outside-upper-display-edge-band")
    let path = SelfTestFixtures.url("feed/settled-frame-repair.json")
    guard let data = try? Data(contentsOf: path), let fixture = try? JSONValue.parse(data),
          let target = Frame.from(fixture.at(path: "target")),
          let scenarios = fixture.at(path: "scenarios")?.arrayValue, scenarios.count == 7 else {
        test.check(false, "settled-frame-repair/nonempty-fixture-load"); return
    }
    for row in scenarios {
        test.check(residentFrameRepairCandidate(initial: Frame.from(row.at(path: "initial")),
            current: Frame.from(row.at(path: "current"))!, target: target) == row.at(path: "candidate")!.boolValue!,
            "settled-frame-repair/" + row.requiredString("name"))
    }
    // An app one point off its target (e.g. a 960-wide floor asked for 959) has
    // landed for the effector; the repair pass must not call it drift.
    let onePoint = Frame(x: target.x, y: target.y, w: target.w + 1, h: target.h)
    let twoPoints = Frame(x: target.x, y: target.y, w: target.w + 2, h: target.h)
    test.check(residentFrameRepairLanded(current: onePoint, target: target)
        && !residentFrameRepairCandidate(initial: onePoint, current: onePoint, target: target)
        && !residentFrameRepairLanded(current: twoPoints, target: target),
        "settled-frame-repair/one-point-app-rounding-has-landed-not-drifted")
}

/// A frame setter that timed out (-25204) counts as issued only when a readback
/// shows the written attribute moved; an unmoved window keeps the honest failure.
func runLateFrameWriteScenarios(test: inout SelfTest) {
    let before = Frame(x: 1, y: 656, w: 2046, h: 623)
    test.check(ResidentLateFrameWrite.answered(.size, before: before, observed: Frame(x: 1, y: 656, w: 2046, h: 495)),
        "late-frame-write/timed-out-size-that-landed-is-answered")
    test.check(ResidentLateFrameWrite.answered(.size, before: before, observed: Frame(x: 1, y: 656, w: 2046, h: 560)),
        "late-frame-write/timed-out-size-the-app-clamped-is-answered-for-the-landing-check")
    test.check(!ResidentLateFrameWrite.answered(.size, before: before, observed: Frame(x: 1, y: 656.25, w: 2046.25, h: 623)),
        "late-frame-write/unmoved-size-within-half-a-point-is-not-answered")
    test.check(!ResidentLateFrameWrite.answered(.size, before: before, observed: Frame(x: 1, y: 784, w: 2046, h: 623)),
        "late-frame-write/a-moved-origin-does-not-answer-a-size-write")
    test.check(ResidentLateFrameWrite.answered(.position, before: before, observed: Frame(x: 1, y: 784, w: 2046, h: 623))
        && !ResidentLateFrameWrite.answered(.position, before: before, observed: Frame(x: 1, y: 656, w: 1023, h: 623)),
        "late-frame-write/position-is-answered-by-origin-only")
    test.check(ResidentLateFrameWrite.budgetNs <= 300_000_000
        && UInt64(ResidentLateFrameWrite.pollIntervalMicroseconds) * 1_000 < ResidentLateFrameWrite.budgetNs,
        "late-frame-write/bounded-poll-budget")

    // The poll on a fake clock: each read costs 100 ms, as a busy app's timeout does.
    func poll(_ reads: [Frame?], authorizedReads: Int = .max) -> (Frame?, Int) {
        var clock: UInt64 = 0, index = 0
        let answer = ResidentLateFrameWrite.awaitAnswer(.size, before: before, frame: { $0 },
            authorized: { index < authorizedReads },
            read: { () -> Frame? in
                clock += 100_000_000
                defer { index += 1 }
                return index < reads.count ? reads[index] : nil
            },
            now: { clock }, pause: { clock += 25_000_000 })
        return (answer, index)
    }
    let landed = Frame(x: 1, y: 656, w: 2046, h: 495)
    let (afterTimedOutRead, readsUntilAnswer) = poll([nil, landed])
    test.check(afterTimedOutRead == landed && readsUntilAnswer == 2,
        "late-frame-write/a-timed-out-readback-keeps-waiting-for-the-answer")
    let (never, readsUntilDeadline) = poll([nil, before, nil, before, nil])
    test.check(never == nil && readsUntilDeadline >= 2 && readsUntilDeadline <= 3,
        "late-frame-write/unanswered-write-stops-at-the-budget")
    test.check(poll([landed], authorizedReads: 0).0 == nil,
        "late-frame-write/lost-authority-ends-the-wait")
}

/// A display showing an identified native full-screen Space has an exact non-desktop
/// context; an unidentified current Space still fails closed.
func runSpaceBaselineScenarios(test: inout SelfTest) {
    func entry(_ id: UInt64, _ type: Int, _ uuid: String?) -> [String: Any] {
        var value: [String: Any] = ["ManagedSpaceID": NSNumber(value: id), "type": type]
        if let uuid { value["uuid"] = uuid }
        return value
    }
    func row(_ display: String, current: UInt64, _ spaces: [[String: Any]]) -> [String: Any] {
        ["Display Identifier": display, "Current Space": ["ManagedSpaceID": NSNumber(value: current)], "Spaces": spaces]
    }
    let rows = [row("MAIN", current: 1, [entry(1, 0, "D1")]),
                row("SIDE", current: 4, [entry(2, 0, "D2"), entry(4, 4, "FS"), entry(5, 4, nil)])]
    guard case .success(let baseline) = ProjectionSpaceBaseline.parse(rows) else {
        test.check(false, "space-baseline/parses-desktop-and-full-screen-Spaces"); return
    }
    test.check(baseline.displays == ["MAIN", "SIDE"] && baseline.desktop.count == 2 && baseline.nonDesktop.count == 1,
        "space-baseline/parses-desktop-and-full-screen-Spaces")
    test.check(baseline.currentContext(display: "SIDE", currentSpaceID: 4)
            == .success(.init(key: "space:uuid:FS", displayId: "SIDE", visible: true, desktop: false))
        && baseline.currentContext(display: "MAIN", currentSpaceID: 1)
            == .success(.init(key: "space:uuid:D1", displayId: "MAIN", visible: true)),
        "space-baseline/full-screen-current-Space-is-an-exact-non-desktop-context")
    let unknown: Bool
    if case .failure(let failure) = baseline.currentContext(display: "SIDE", currentSpaceID: 5),
       failure.code == "independent_current_display_space_unavailable" { unknown = true } else { unknown = false }
    let foreign: Bool
    if case .failure = baseline.currentContext(display: "MAIN", currentSpaceID: 4) { foreign = true } else { foreign = false }
    test.check(unknown && foreign, "space-baseline/unidentified-or-other-display-Space-fails-closed")
    let duplicate: Bool
    if case .failure(let failure) = ProjectionSpaceBaseline.parse([row("MAIN", current: 1, [entry(1, 0, "D1"), entry(1, 4, "FS")])]),
       failure.code == "independent_space_identity_ambiguous" { duplicate = true } else { duplicate = false }
    test.check(duplicate, "space-baseline/duplicate-Space-id-across-kinds-is-ambiguous")
}
