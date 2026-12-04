import Foundation

enum RailDockEdge: String, Codable {
    case top, bottom, left, right
}

/// The rollback representation contains only the old dock edge/fraction pair.
/// Old values are accepted only as a complete tuple with a normalized fraction.
struct LegacyDock: Equatable {
    let edge: RailDockEdge
    let fraction: Double

    init?(edgeKey: String, fraction: Double) {
        guard let edge = RailDockEdge(rawValue: edgeKey), isUnitCoordinate(fraction) else { return nil }
        self.edge = edge
        self.fraction = fraction
    }
}

enum RailPlacement: Equatable {
    case docked(LegacyDock)
    // Display-relative fractions of available travel from the lower-left
    // usable origin. Geometry, screen selection and clamping live in the host.
    case free(x: Double, y: Double)
}

enum PlacementRestore: Equatable {
    case stored(RailPlacementRecord)
    case migrated(RailPlacementRecord)
    case none
}

struct PlacementWrite: Equatable {
    enum LegacyAction: Equatable {
        case keep
        case replace(LegacyDock)
    }
    let activeRecord: Data
    let legacy: LegacyAction
}

/// Pure v1 persistence envelope. Typed creation and decoding share validation.
/// Encoding contains one tagged payload; even null fields from the other mode
/// are rejected on decode. A disconnected display's valid UUID is kept intact.
struct RailPlacementRecord: Codable, Equatable {
    static let version = 1
    static let maximumRecordBytes = 2_048
    private static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    let displayUUID: UUID
    let placement: RailPlacement

    init?(displayUUID: UUID, placement: RailPlacement) {
        guard displayUUID != Self.zeroUUID else { return nil }
        if case let .free(x, y) = placement {
            guard isUnitCoordinate(x), isUnitCoordinate(y) else { return nil }
        }
        self.displayUUID = displayUUID
        self.placement = placement
    }

    private enum Key: String, CodingKey { case version, displayUUID, kind, edge, fraction, x, y }
    private enum Kind: String, Codable { case free, docked }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        func invalid(_ field: Key) -> DecodingError {
            .dataCorruptedError(forKey: field, in: fields, debugDescription: "Invalid placement record")
        }
        guard try fields.decode(Int.self, forKey: .version) == Self.version else { throw invalid(.version) }
        let uuid = try fields.decode(UUID.self, forKey: .displayUUID)
        let placement: RailPlacement
        switch try fields.decode(Kind.self, forKey: .kind) {
        case .docked:
            guard !fields.contains(.x), !fields.contains(.y) else { throw invalid(.kind) }
            let edgeKey = try fields.decode(String.self, forKey: .edge)
            let fraction = try fields.decode(Double.self, forKey: .fraction)
            guard let dock = LegacyDock(edgeKey: edgeKey, fraction: fraction) else { throw invalid(.edge) }
            placement = .docked(dock)
        case .free:
            guard !fields.contains(.edge), !fields.contains(.fraction) else { throw invalid(.kind) }
            let x = try fields.decode(Double.self, forKey: .x)
            let y = try fields.decode(Double.self, forKey: .y)
            placement = .free(x: x, y: y)
        }
        guard let record = Self(displayUUID: uuid, placement: placement) else { throw invalid(.kind) }
        self = record
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: Key.self)
        try fields.encode(Self.version, forKey: .version)
        try fields.encode(displayUUID, forKey: .displayUUID)
        switch placement {
        case let .docked(dock):
            try fields.encode(Kind.docked, forKey: .kind)
            try fields.encode(dock.edge, forKey: .edge)
            try fields.encode(dock.fraction, forKey: .fraction)
        case let .free(x, y):
            try fields.encode(Kind.free, forKey: .kind)
            try fields.encode(x, forKey: .x)
            try fields.encode(y, forKey: .y)
        }
    }

    /// Prefer a valid record regardless of current monitor availability. Only
    /// the caller can provide a stable UUID when restoring from the old tuple.
    /// This never writes back, including on an unsupported schema version.
    static func restore(recordData: Data?, legacy: LegacyDock?, migrationDisplayUUID: UUID?) -> PlacementRestore {
        if let recordData, recordData.count <= maximumRecordBytes,
           let record = try? JSONDecoder().decode(Self.self, from: recordData) {
            return .stored(record)
        }
        guard let legacy, let migrationDisplayUUID,
              let migrated = Self(displayUUID: migrationDisplayUUID, placement: .docked(legacy)) else {
            return .none
        }
        return .migrated(migrated)
    }

    /// Prepare a whole-record replacement for a host-confirmed drop. A free
    /// drop leaves whatever legacy keys exist untouched, including an absent
    /// mirror. Only a dock drop proposes replacing that pair.
    func preparedWrite() throws -> PlacementWrite {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(self)
        let action: PlacementWrite.LegacyAction
        switch placement {
        case let .docked(dock): action = .replace(dock)
        case .free: action = .keep
        }
        return PlacementWrite(activeRecord: data, legacy: action)
    }
}

private func isUnitCoordinate(_ value: Double) -> Bool {
    value.isFinite && (0...1).contains(value)
}
