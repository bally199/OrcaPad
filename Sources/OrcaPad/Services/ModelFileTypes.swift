// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import UniformTypeIdentifiers

/// The model files the app imports (what desktop's import dialog offers,
/// short of textured meshes and SVG, which has its own command).
enum ModelFileTypes {
    static let extensions = ["stl", "obj", "amf", "3mf", "step", "stp", "drc", "oltp"]

    static let all: [UTType] = extensions.compactMap {
        UTType(filenameExtension: $0, conformingTo: .data)
    }

    static func isStep(_ url: URL) -> Bool {
        ["step", "stp"].contains(url.pathExtension.lowercased())
    }
}
