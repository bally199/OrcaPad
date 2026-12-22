// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import MetalKit
import simd

/// The 3D canvases' view. It draws at full rate while something moves and
/// slows down when the picture stands still: the desktop draws on change
/// only, and a tablet left on a plate should not run its battery down.
/// It never stops, so a change nobody announced still shows at once.
@MainActor
final class CanvasView: MTKView {
    private static let movingRate = 60
    private static let stillRate = 8
    private static let stillAfter: CFTimeInterval = 1

    private var movedAt = CACurrentMediaTime()
    private var lastCamera: simd_float4x4?

    /// Something changed, or is about to.
    func wake() {
        movedAt = CACurrentMediaTime()
        if preferredFramesPerSecond != Self.movingRate {
            preferredFramesPerSecond = Self.movingRate
        }
    }

    /// Called with every frame's view-projection matrix.
    func drew(camera: simd_float4x4) {
        if camera != lastCamera {
            lastCamera = camera
            wake()
        } else if preferredFramesPerSecond != Self.stillRate,
                  CACurrentMediaTime() - movedAt > Self.stillAfter {
            preferredFramesPerSecond = Self.stillRate
        }
    }

    // Every touch and pointer move passes here first.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        wake()
        return super.hitTest(point, with: event)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        wake()
    }
}
