import Foundation

enum DockEdge: String, CaseIterable {
    // Fresh ties follow the existing rail order. In macOS screen coordinates, top is max Y.
    case top, bottom, left, right
}

/// Coordinates are AppKit screen points. Full-frame containment determines
/// ownership independently from the visibleFrame used for edge distances.
struct RailDragDisplay: Equatable {
    let uuid: UUID
    let frame: CGRect
    let usable: CGRect

    static func containing(_ point: CGPoint, among displays: [Self]) -> Self? {
        // Half-open bounds give a shared seam to exactly one adjacent display.
        // Mirrored/overlapping frames use a stable UUID order instead of a
        // transient screen-array order.
        displays.filter {
            point.x >= $0.frame.minX && point.x < $0.frame.maxX &&
            point.y >= $0.frame.minY && point.y < $0.frame.maxY
        }.min { $0.uuid.uuidString < $1.uuid.uuidString }
    }
}

/// One hysteresis target per gesture. Release uses the same selection rule as
/// motion, so a stale preview cannot dock outside its display or exit band.
struct RailDragTargetState {
    struct Target: Equatable {
        let display: RailDragDisplay
        let selection: DockEdgeSelection.Selection
        var edge: DockEdge { selection.edge }
    }
    private(set) var active: Target?

    mutating func update(pointer: CGPoint, railFrame: CGRect, display: RailDragDisplay?) {
        if let display, let selection = DockEdgeSelection.select(railFrame: railFrame, pointer: pointer, usableRect: display.usable,
                previous: active?.display == display ? active?.selection : nil) {
            active = Target(display: display, selection: selection)
        } else {
            active = nil
        }
    }
}

/// Minimum Euclidean distance from the rail perimeter to each finite usable
/// edge segment. Screen ownership comes from the cursor, not this rectangle.
enum DockEdgeSelection {
    struct Selection: Equatable {
        let edge: DockEdge
        // This is a property of acquisition, not of the current geometry.
        let usedPointerTieBreak: Bool
    }
    private static let enterDistance: CGFloat = 32
    private static let exitDistance: CGFloat = 48

    static func select(railFrame: CGRect, pointer: CGPoint, usableRect: CGRect, previous: Selection?) -> Selection? {
        guard valid(railFrame), valid(usableRect), pointer.x.isFinite, pointer.y.isFinite else { return nil }
        let perimeter = DockEdge.allCases.map { segment($0, of: railFrame) }
        func gap(_ a: ClosedRange<CGFloat>, _ b: ClosedRange<CGFloat>) -> CGFloat {
            max(0, a.lowerBound - b.upperBound, b.lowerBound - a.upperBound)
        }
        func distance(to edge: DockEdge) -> CGFloat {
            let target = segment(edge, of: usableRect)
            return perimeter.map { railEdge in
                return hypot(gap(railEdge.x, target.x), gap(railEdge.y, target.y))
            }.min() ?? .infinity
        }
        let distances = Dictionary(uniqueKeysWithValues: DockEdge.allCases.map { ($0, distance(to: $0)) })
        func opposingEntry(_ edge: DockEdge) -> Bool {
            let opposite: DockEdge
            switch edge {
            case .top: opposite = .bottom
            case .bottom: opposite = .top
            case .left: opposite = .right
            case .right: opposite = .left
            }
            return distances[opposite, default: .infinity] <= enterDistance
        }
        func pointerDistance(_ edge: DockEdge) -> CGFloat {
            let target = segment(edge, of: usableRect)
            return hypot(gap(pointer.x...pointer.x, target.x), gap(pointer.y...pointer.y, target.y))
        }

        // An ordinary acquired edge keeps its own 48-point exit band even
        // if its opposite later comes near. A pointer-acquired edge uses
        // that same pointer rule until it is released.
        if let previous, distances[previous.edge, default: .infinity] <= exitDistance,
           !previous.usedPointerTieBreak || pointerDistance(previous.edge) <= exitDistance { return previous }
        var best: Selection?
        var bestDistance = CGFloat.infinity
        for edge in DockEdge.allCases {
            let candidate = distances[edge, default: .infinity]
            guard candidate <= enterDistance, candidate < bestDistance else { continue }
            // The full-width/height ambiguity applies at acquisition only.
            let ambiguousPair = opposingEntry(edge)
            guard !ambiguousPair || pointerDistance(edge) <= enterDistance else { continue }
            best = Selection(edge: edge, usedPointerTieBreak: ambiguousPair)
            bestDistance = candidate
        }
        return best
    }

    private static func valid(_ rect: CGRect) -> Bool {
        let x = rect.origin.x, y = rect.origin.y, width = rect.size.width, height = rect.size.height
        return x.isFinite && y.isFinite && width > 0 && height > 0 &&
            width < .greatestFiniteMagnitude && height < .greatestFiniteMagnitude &&
            (x + width).isFinite && (y + height).isFinite && x + width > x && y + height > y
    }

    private static func segment(_ edge: DockEdge, of rect: CGRect)
        -> (x: ClosedRange<CGFloat>, y: ClosedRange<CGFloat>) {
        switch edge {
        case .top: return (rect.minX...rect.maxX, rect.maxY...rect.maxY)
        case .bottom: return (rect.minX...rect.maxX, rect.minY...rect.minY)
        case .left: return (rect.minX...rect.minX, rect.minY...rect.maxY)
        case .right: return (rect.maxX...rect.maxX, rect.minY...rect.maxY)
        }
    }
}
