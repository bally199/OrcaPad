// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

#if DEBUG
import OSLog
import UIKit

/// Names the layers that are still animating, for UI tests that find that the
/// app never comes to rest. Started with `-debug.animations YES`.
@MainActor
enum AnimationProbe {
    private static let logger = Logger(subsystem: "ie.duz.OrcaPad", category: "animations")

    static func startIfAsked() {
        guard UserDefaults.standard.bool(forKey: "debug.animations") else { return }
        Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                report()
            }
        }
    }

    private static func report() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { visit(window.layer, path: "\(type(of: window))") }
        }
    }

    private static func visit(_ layer: CALayer, path: String) {
        for key in layer.animationKeys() ?? [] {
            guard let animation = layer.animation(forKey: key) else { continue }
            let what = "\(key) \(type(of: animation)) duration \(animation.duration) repeats \(animation.repeatCount)"
            logger.log("\(what, privacy: .public) in \(path.suffix(700), privacy: .public) \(layer.frame.debugDescription, privacy: .public)")
        }
        for child in layer.sublayers ?? [] {
            let owner = child.delegate.map { "\(type(of: $0))" } ?? "\(type(of: child))"
            visit(child, path: path + " > " + owner)
        }
    }
}
#endif
