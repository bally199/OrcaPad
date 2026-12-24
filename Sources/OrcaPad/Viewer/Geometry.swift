// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import OrcaBridge
import simd

// MARK: - Vertex formats (must match the vertex descriptors in Renderer)

/// Lit triangle vertices: position + normal.
struct VertexPNC: Sendable {
    var position: SIMD3<Float>
    var normal: SIMD3<Float>
}

/// Unlit line vertices: position + color.
struct VertexPC: Sendable {
    var position: SIMD3<Float>
    var color: SIMD4<Float>
}

// MARK: - Geometry builders

/// The plate's colours in desktop's two themes (Bed3D::DEFAULT_MODEL_COLOR,
/// PartPlate::LINE_TOP_* and their _DARK versions).
struct BedPalette: Sendable, Equatable {
    var plate: SIMD4<Float>
    var gridThin: SIMD4<Float>
    var gridBold: SIMD4<Float>
    var edge: SIMD4<Float>
    /// The other plates of the project.
    var otherEdge: SIMD4<Float>
    var otherGrid: SIMD4<Float>

    static let dark = BedPalette(
        plate: SIMD4(0.255, 0.255, 0.283, 1),
        gridThin: SIMD4(0.298, 0.298, 0.333, 1),
        gridBold: SIMD4(0.384, 0.384, 0.412, 1),
        edge: SIMD4(0.52, 0.52, 0.55, 1),
        otherEdge: SIMD4(0.431, 0.431, 0.463, 1),
        otherGrid: SIMD4(0.384, 0.384, 0.412, 1))
    static let light = BedPalette(
        plate: SIMD4(0.326, 0.337, 0.337, 1),
        gridThin: SIMD4(0.416, 0.427, 0.425, 1),
        gridBold: SIMD4(0.529, 0.545, 0.533, 1),
        edge: SIMD4(0.64, 0.65, 0.645, 1),
        otherEdge: SIMD4(0.62, 0.62, 0.62, 1),
        otherGrid: SIMD4(0.78, 0.78, 0.78, 1))
}

enum Geometry {
    /// The printer's plate as two triangles in the bed-centered viewer
    /// frame, a hair under the grid.
    static func bedSurface(for bed: EngineBed, palette: BedPalette) -> [VertexPC] {
        guard bed.maxX > bed.minX, bed.maxY > bed.minY else { return [] }
        let center = bed.center
        func corner(_ x: Float, _ y: Float) -> VertexPC {
            VertexPC(
                position: CoordinateMapper.viewerPoint(
                    fromEngine: SIMD3(x, y, -0.2), bedCenter: center),
                color: palette.plate)
        }
        let a = corner(bed.minX, bed.minY), b = corner(bed.maxX, bed.minY)
        let c = corner(bed.maxX, bed.maxY), d = corner(bed.minX, bed.maxY)
        return [a, b, c, a, c, d]
    }

    /// The plate grid (desktop Bed_2D::generate_grid): 10 mm lines counted
    /// from the plate's origin, every fifth one stronger, wider steps on
    /// very large beds, and the plate's edge. `bed` is in engine (z-up)
    /// millimetres.
    static func bedGrid(for bed: EngineBed, palette: BedPalette) -> [VertexPC] {
        guard bed.maxX > bed.minX, bed.maxY > bed.minY else { return [] }
        let center = bed.center
        var verts: [VertexPC] = []
        func line(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float, _ color: SIMD4<Float>) {
            for (x, y) in [(x0, y0), (x1, y1)] {
                verts.append(VertexPC(
                    position: CoordinateMapper.viewerPoint(
                        fromEngine: SIMD3(x, y, 0), bedCenter: center),
                    color: color))
            }
        }
        let shortEdge = min(bed.maxX - bed.minX, bed.maxY - bed.minY)
        let step: Float = shortEdge >= 6000 ? 100 : shortEdge >= 1200 ? 50 : shortEdge >= 600 ? 20 : 10
        var index = 1
        while bed.minX + Float(index) * step < bed.maxX {
            let x = bed.minX + Float(index) * step
            line(x, bed.minY, x, bed.maxY, index % 5 == 0 ? palette.gridBold : palette.gridThin)
            index += 1
        }
        index = 1
        while bed.minY + Float(index) * step < bed.maxY {
            let y = bed.minY + Float(index) * step
            line(bed.minX, y, bed.maxX, y, index % 5 == 0 ? palette.gridBold : palette.gridThin)
            index += 1
        }
        line(bed.minX, bed.minY, bed.maxX, bed.minY, palette.edge)
        line(bed.maxX, bed.minY, bed.maxX, bed.maxY, palette.edge)
        line(bed.maxX, bed.maxY, bed.minX, bed.maxY, palette.edge)
        line(bed.minX, bed.maxY, bed.minX, bed.minY, palette.edge)
        return verts
    }

    /// Unit cube centred on the origin (scaled/positioned by the model matrix).
    static func unitCube() -> (vertices: [VertexPNC], indices: [UInt32]) {
        // (normal, tangent, bitangent) per face — consistent quad corners.
        let faces: [(n: SIMD3<Float>, t: SIMD3<Float>, b: SIMD3<Float>)] = [
            (SIMD3(0, 0, 1), SIMD3(1, 0, 0), SIMD3(0, 1, 0)),
            (SIMD3(0, 0, -1), SIMD3(-1, 0, 0), SIMD3(0, 1, 0)),
            (SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0)),
            (SIMD3(-1, 0, 0), SIMD3(0, 0, 1), SIMD3(0, 1, 0)),
            (SIMD3(0, 1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, -1)),
            (SIMD3(0, -1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, 1)),
        ]
        var verts: [VertexPNC] = []
        var indices: [UInt32] = []
        let h: Float = 0.5
        for f in faces {
            let center = f.n * h
            let base = UInt32(verts.count)
            for (u, v) in [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)] {
                let p = center + f.t * (Float(u) * h) + f.b * (Float(v) * h)
                verts.append(VertexPNC(position: p, normal: f.n))
            }
            indices.append(contentsOf: [0, 1, 2, 0, 2, 3].map { $0 + base })
        }
        return (verts, indices)
    }
}

// MARK: - Engine mesh → viewer mesh

extension Geometry {
    /// Expands an owned engine-space mesh into viewer-space, per-face
    /// duplicated vertices with flat normals. The object pivot is removed
    /// here and restored by CoordinateMapper.modelMatrix per instance.
    static func expandFlat(mesh: SceneMesh) -> (verts: [VertexPNC], idx: [UInt32]) {
        guard !mesh.positions.isEmpty,
              !mesh.indices.isEmpty,
              mesh.indices.count.isMultiple(of: 3),
              mesh.indices.allSatisfy({ Int($0) < mesh.positions.count }) else {
            return ([], [])
        }
        func point(_ index: Int) -> SIMD3<Float> {
            // Object-local frame: the pivot is already subtracted and the
            // bed anchor is applied per-instance by CoordinateMapper.
            CoordinateMapper.viewerPoint(
                fromEngine: mesh.positions[index] - mesh.pivot,
                bedCenter: .zero
            )
        }
        var verts: [VertexPNC] = []
        verts.reserveCapacity(mesh.indices.count)
        for triangle in 0..<(mesh.indices.count / 3) {
            let a = point(Int(mesh.indices[triangle * 3]))
            let b = point(Int(mesh.indices[triangle * 3 + 1]))
            let c = point(Int(mesh.indices[triangle * 3 + 2]))
            var normal = simd_cross(b - a, c - a)
            let length = simd_length(normal)
            normal = length > 1e-12
                ? normal / length
                : SIMD3<Float>(repeating: 0)
            verts.append(VertexPNC(position: a, normal: normal))
            verts.append(VertexPNC(position: b, normal: normal))
            verts.append(VertexPNC(position: c, normal: normal))
        }
        // Face-duplicated vertices need sequential indices.
        return (verts, (0..<verts.count).map { UInt32($0) })
    }
}
