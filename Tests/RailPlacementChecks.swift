import Foundation
import CoreGraphics

/// An in-memory stand-in for two independent preference representations.
/// Creates no files or domain and never calls a window or preferences API.
private struct FakeStore {
    var active: Data?
    var legacy: LegacyDock?

    mutating func apply(_ write: PlacementWrite) {
        active = write.activeRecord
        if case let .replace(dock) = write.legacy { legacy = dock }
    }
}

@main
enum PlacementChecks {
    static func main() throws {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            guard condition() else {
                FileHandle.standardError.write(Data(("FAIL " + label + "\n").utf8))
                exit(1)
            }
            count += 1
        }
        let primary = UUID(uuidString: "A4F7C02D-7255-4932-82B9-FF09D5B4FFEF")!
        let secondary = UUID(uuidString: "B7126C5B-02A1-45FB-9A53-26A31337C35D")!
        let nilID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        let old = LegacyDock(edgeKey: "left", fraction: 0.25)!
        let dock = LegacyDock(edgeKey: "bottom", fraction: 0.8)!
        let free = RailPlacementRecord(displayUUID: secondary, placement: .free(x: 0.2, y: 0.7))!
        let redock = RailPlacementRecord(displayUUID: secondary, placement: .docked(dock))!
        let migrated = RailPlacementRecord(displayUUID: primary, placement: .docked(old))!
        var storage = FakeStore(active: nil, legacy: old)

        func restore(_ store: FakeStore, migrationDisplay: UUID? = primary) -> PlacementRestore {
            RailPlacementRecord.restore(recordData: store.active, legacy: store.legacy,
                                        migrationDisplayUUID: migrationDisplay)
        }
        check(restore(storage) == .migrated(migrated), "old edge/fraction migrates using the caller's display UUID")
        check(storage.active == nil && storage.legacy == old, "restore does not issue writes")
        check(restore(storage, migrationDisplay: nil) == .none, "no migration without a known display")
        check(restore(storage, migrationDisplay: nilID) == .none, "zero display UUID is not valid for migration")

        let freeWrite = try free.preparedWrite()
        storage.apply(freeWrite)
        check(freeWrite.legacy == .keep && storage.legacy == old, "drop to free keeps the previous mirror")
        check(restore(storage) == .stored(free), "first relaunch picks the free record over legacy")
        check(restore(storage, migrationDisplay: nil) == .stored(free), "stored UUID is independent of connected displays")
        let dockWrite = try redock.preparedWrite()
        storage.apply(dockWrite)
        check(dockWrite.legacy == .replace(dock) && storage.legacy == dock, "redock mirrors just its dock data")
        check(restore(storage) == .stored(redock), "second relaunch restores only the redocked record")
        check(restore(FakeStore(active: dockWrite.activeRecord, legacy: old)) == .stored(redock),
              "valid new dock wins over stale legacy")

        let freeKeys = try JSONSerialization.jsonObject(with: freeWrite.activeRecord) as? [String: Any]
        let dockKeys = try JSONSerialization.jsonObject(with: dockWrite.activeRecord) as? [String: Any]
        check(freeKeys.map { Set($0.keys) } == Set(["version", "displayUUID", "kind", "x", "y"]),
              "free record has no dock fields")
        check(dockKeys.map { Set($0.keys) } == Set(["version", "displayUUID", "kind", "edge", "fraction"]),
              "docked record has no free fields")
        check(freeKeys?["displayUUID"] as? String == secondary.uuidString, "display UUID is persisted as a string")
        check(RailPlacementRecord(displayUUID: nilID, placement: .docked(dock)) == nil, "reject zero UUID")
        check(LegacyDock(edgeKey: "diagonal", fraction: 0.5) == nil, "reject unknown legacy edge")
        for value in [-Double.infinity, -0.01, 1.01, .infinity, .nan] {
            check(LegacyDock(edgeKey: "top", fraction: value) == nil, "reject invalid legacy fraction")
            check(RailPlacementRecord(displayUUID: primary, placement: .free(x: value, y: 0.5)) == nil,
                  "reject invalid normalized x")
            check(RailPlacementRecord(displayUUID: primary, placement: .free(x: 0.5, y: value)) == nil,
                  "reject invalid normalized y")
        }
        for (edge, fraction) in [("top", 0.0), ("bottom", 1.0), ("left", 0.0), ("right", 1.0)] {
            let legacy = LegacyDock(edgeKey: edge, fraction: fraction)!
            let record = RailPlacementRecord(displayUUID: primary, placement: .docked(legacy))!
            let encoded = try JSONEncoder().encode(record)
            let decoded = try JSONDecoder().decode(RailPlacementRecord.self, from: encoded)
            check(decoded == record, "all four legacy edges and range endpoints round-trip")
        }
        let endpoints = RailPlacementRecord(displayUUID: primary, placement: .free(x: 0, y: 1))!
        let endpointsWrite = try endpoints.preparedWrite()
        check(restore(FakeStore(active: endpointsWrite.activeRecord, legacy: nil)) == .stored(endpoints),
              "free endpoints round-trip without a legacy tuple")

        let invalidBodies = [
            #"{"version":2,"displayUUID":"UUID","kind":"free","x":0,"y":1}"#,
            #"{"version":1,"displayUUID":19,"kind":"free","x":0,"y":1}"#,
            #"{"version":1,"displayUUID":"not-a-uuid","kind":"free","x":0,"y":1}"#,
            #"{"version":1,"kind":"free","x":0,"y":1}"#,
            #"{"version":1,"displayUUID":"UUID","kind":"free","x":0}"#,
            #"{"version":1,"displayUUID":"UUID","kind":"free","x":-0.01,"y":0}"#,
            #"{"version":1,"displayUUID":"UUID","kind":"free","x":0,"y":1.01}"#,
            #"{"version":1,"displayUUID":"UUID","kind":"free","x":1e999,"y":0}"#,
            #"{"version":1,"displayUUID":"UUID","kind":"free","x":0,"y":0,"edge":null}"#,
            #"{"version":1,"displayUUID":"UUID","kind":"docked","edge":"top","fraction":0,"x":0,"y":0}"#,
            #"{"version":1,"displayUUID":"UUID","kind":"docked","edge":"top","fraction":2}"#,
            #"{"version":1,"displayUUID":"UUID","kind":"docked","edge":"unknown","fraction":0}"#,
            #"{"version":1,"displayUUID":"UUID","kind":"both","x":0,"y":0}"#,
            "not JSON"
        ].map { Data($0.replacingOccurrences(of: "\"UUID\"", with: "\"\(primary.uuidString)\"").utf8) }
        var atLimit = freeWrite.activeRecord
        atLimit.append(Data(repeating: 0x20, count: RailPlacementRecord.maximumRecordBytes - atLimit.count))
        check(restore(FakeStore(active: atLimit, legacy: old)) == .stored(free), "size cap is inclusive")
        var aboveLimit = atLimit
        aboveLimit.append(0x20)
        for invalid in invalidBodies + [aboveLimit] {
            let broken = FakeStore(active: invalid, legacy: old)
            check(restore(broken) == .migrated(migrated), "invalid active record falls back to valid legacy")
            check(broken.active == invalid, "fallback does not delete or overwrite the input")
            check(restore(FakeStore(active: invalid, legacy: nil)) == .none,
                  "invalid active record with no valid legacy is not restored")
        }
        let firstFrame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let upperFrame = CGRect(x: 800, y: 200, width: 700, height: 600)
        let first = RailDragDisplay(uuid: primary, frame: firstFrame, usable: firstFrame)
        let upper = RailDragDisplay(uuid: secondary, frame: upperFrame, usable: upperFrame)
        let mirrored = RailDragDisplay(uuid: secondary, frame: firstFrame, usable: firstFrame)
        var drag = RailDragTargetState()
        func move(_ x: CGFloat, _ y: CGFloat, width: CGFloat = 2, height: CGFloat = 2) -> RailDragTargetState.Target? {
            let pointer = CGPoint(x: x, y: y)
            let rail = CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
            drag.update(pointer: pointer, railFrame: rail, display: RailDragDisplay.containing(pointer, among: [upper, first]))
            return drag.active
        }
        check(move(400, 300) == nil, "central drag selects no ghost target")
        check(move(400, 566) == nil && move(400, 567)?.edge == .top, "32pt entry from the rail perimeter")
        check(move(790, 551)?.edge == .top && move(790, 550)?.edge == .right, "48pt retained top at the corner, then retarget")
        check(move(800, 420)?.display == upper && drag.active?.edge == .left, "upper screen owns the inner seam")
        check(move(800, 199) == nil, "gap is not an eligible display")
        check(move(10, 590)?.edge == .top, "fresh corner tie uses top before left")
        check(move(400, 300) == nil && move(9, 300)?.edge == .left, "exit clears hysteresis for re-entry")
        check(RailDragDisplay.containing(CGPoint(x: 10, y: 10), among: [mirrored, first]) == first,
              "mirrored ownership is independent of input ordering")
        check(DockEdgeSelection.select(railFrame: CGRect(x: -130, y: 590, width: 20, height: 20), pointer: .zero, usableRect: firstFrame,
                                       previous: nil) == nil, "edge extensions are not eligible")
        drag = RailDragTargetState()
        check(move(617, 300, width: 300, height: 52) == nil, "wide rail with a 33pt right gap does not enter")
        check(move(618, 300, width: 300, height: 52)?.edge == .right, "leading edge enters at 32pt with pointer 182pt away")
        check(move(602, 300, width: 300, height: 52)?.edge == .right &&
              move(601, 300, width: 300, height: 52) == nil, "48pt exit applies to the same leading edge")
        check(move(400, 452, width: 52, height: 240)?.edge == .top, "vertical rail leads into the top edge")
        check(move(930, 550, width: 160, height: 52) == nil, "crossing displays discards old top hysteresis")
        check(move(900, 550, width: 160, height: 52)?.display == upper, "pointer owns the target monitor")
        check(move(803, 199, width: 300, height: 60) == nil, "a rail crossing the gap cannot override pointer ownership")
        check(DockEdgeSelection.select(railFrame: CGRect(x: -50, y: 619, width: 30, height: 30),
                                       pointer: .zero, usableRect: firstFrame, previous: nil)?.edge == .top,
              "nearest corner uses Euclidean gap and stable order")
        check(DockEdgeSelection.select(railFrame: CGRect(x: -60, y: 625, width: 35, height: 35),
                                       pointer: .zero, usableRect: firstFrame, previous: nil) == nil,
              "diagonal corner gap over 32 does not enter")
        check(DockEdgeSelection.select(railFrame: CGRect(x: 20, y: 20, width: -5, height: 10),
                                       pointer: .zero, usableRect: firstFrame,
                                       previous: .init(edge: .left, usedPointerTieBreak: false)) == nil, "invalid rail dimensions fail closed")
        let wide = CGRect(x: 0, y: 250, width: 800, height: 52)
        let tall = CGRect(x: 350, y: 0, width: 52, height: 600)
        func narrow(_ frame: CGRect, _ x: CGFloat, _ y: CGFloat, _ prior: DockEdge? = nil) -> DockEdge? {
            DockEdgeSelection.select(railFrame: frame, pointer: CGPoint(x: x, y: y),
                                     usableRect: firstFrame, previous: prior.map {
                                         .init(edge: $0, usedPointerTieBreak: true)
                                     })?.edge
        }
        check(narrow(wide, 400, 275) == nil && narrow(tall, 375, 300) == nil,
              "full-width or full-height rail can drop freely in the middle")
        check(narrow(wide, 20, 275) == .left && narrow(wide, 780, 275) == .right &&
              narrow(tall, 375, 20) == .bottom && narrow(tall, 375, 580) == .top,
              "opposing edge ties use pointer intent in either dimension")
        check(narrow(wide, 48, 275, .left) == .left && narrow(wide, 49, 275, .left) == nil,
              "ambiguous-pair retention still uses the inclusive 48 point threshold")
        let narrowBounds = CGRect(x: 0, y: 0, width: 280, height: 600)
        let narrowDisplay = RailDragDisplay(uuid: primary, frame: narrowBounds, usable: narrowBounds)
        var regressionFailures = 0
        for (width, shift) in [(200.0, 4.0), (217.0, 1.0)] {
            var target = RailDragTargetState()
            func shiftRail(_ x: CGFloat) {
                target.update(pointer: CGPoint(x: x + width / 2, y: 275),
                              railFrame: CGRect(x: x, y: 250, width: width, height: 50), display: narrowDisplay)
            }
            shiftRail(30)
            check(target.active?.edge == .left, "acquire ordinary left target once")
            shiftRail(30 + shift)
            if target.active?.edge != .left {
                print("FAIL ordinary target width=\(width) shift=\(shift) lost its 48pt hysteresis")
                regressionFailures += 1
                continue
            }
            shiftRail(48)
            check(target.active?.edge == .left, "ordinary target retains at exactly 48")
            shiftRail(49)
            check(target.active?.edge == .right, "ordinary target can retarget after 48")
        }
        guard regressionFailures == 0 else { exit(1) }
        print("\(count) synthetic placement assertions passed")
    }
}
