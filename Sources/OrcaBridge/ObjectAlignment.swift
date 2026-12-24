// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

/// Desktop's Align/Distribute menu, in its order; the raw values are those
/// of `orca_plater_align`.
public enum ObjectAlignment: Int32, CaseIterable, Sendable {
    case distributeX = 0, distributeY, distributeZ
    case left, centerX, right
    case front, centerY, back
    case bottom, centerZ, top

    public var label: String {
        switch self {
        case .distributeX: "Distribute left-right (X)"
        case .distributeY: "Distribute front-back (Y)"
        case .distributeZ: "Distribute top-bottom (Z)"
        case .left: "Align left (-X)"
        case .centerX: "Align left-right center (X)"
        case .right: "Align right (+X)"
        case .front: "Align front (-Y)"
        case .centerY: "Align front-back center (Y)"
        case .back: "Align back (+Y)"
        case .bottom: "Align bottom (-Z)"
        case .centerZ: "Align top-bottom center (Z)"
        case .top: "Align top (+Z)"
        }
    }

    public var symbol: String {
        switch self {
        case .distributeX: "distribute.horizontal.center"
        case .distributeY, .distributeZ: "distribute.vertical.center"
        case .left: "align.horizontal.left"
        case .centerX: "align.horizontal.center"
        case .right: "align.horizontal.right"
        case .front, .bottom: "align.vertical.bottom"
        case .centerY, .centerZ: "align.vertical.center"
        case .back, .top: "align.vertical.top"
        }
    }

    /// How many things it takes.
    public var minimumCount: Int { rawValue < 3 ? 3 : 2 }
}

/// Desktop's Mesh Boolean gizmo.
public enum MeshBooleanOperation: Int32, CaseIterable, Sendable {
    case union = 0, difference, intersection

    public var label: String {
        switch self {
        case .union: "Union"
        case .difference: "Difference"
        case .intersection: "Intersection"
        }
    }
}
