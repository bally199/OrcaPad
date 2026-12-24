// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI
import UIKit

/// Dialogs that come from plugin code, at any moment and over whatever is on
/// screen. An alert attached to a SwiftUI view does not show while a sheet
/// covers that view, so these are presented on top through UIKit.
@MainActor
enum PluginDialogs {
    static func ask(title: String, text: String, accept: String, refuse: String) async -> Bool {
        await choose(title: title, text: text, buttons: [(refuse, .cancel), (accept, .default)]) == 1
    }

    /// orca.host.ui.message: the id of the button that was pressed.
    static func message(title: String, text: String, buttons: String) async -> String {
        let choices: [(id: String, title: String, style: UIAlertAction.Style)]
        switch buttons {
        case "ok_cancel": choices = [("cancel", "Cancel", .cancel), ("ok", "OK", .default)]
        case "yes_no": choices = [("no", "No", .cancel), ("yes", "Yes", .default)]
        case "yes_no_cancel":
            choices = [("cancel", "Cancel", .cancel), ("no", "No", .default), ("yes", "Yes", .default)]
        default: choices = [("ok", "OK", .default)]
        }
        return choices[await choose(title: title, text: text, buttons: choices.map { ($0.title, $0.style) })].id
    }

    static func present(_ controller: UIViewController) async throws {
        try await topController().present(controller, animated: true)
    }

    private static func choose(
        title: String, text: String, buttons: [(String, UIAlertAction.Style)]
    ) async -> Int {
        let presenter: UIViewController
        do {
            presenter = try await topController()
        } catch {
            return 0 // the app is closing: the cautious answer
        }
        return await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: title, message: text, preferredStyle: .alert)
            for (index, button) in buttons.enumerated() {
                alert.addAction(UIAlertAction(title: button.0, style: button.1) { _ in
                    continuation.resume(returning: index)
                })
            }
            presenter.present(alert, animated: true)
        }
    }

    /// The controller on top, once there is one that is not on its way in or
    /// out, and no other dialog is waiting for an answer.
    private static func topController() async throws -> UIViewController {
        while true {
            let window = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .filter { $0.activationState == .foregroundActive }
                .compactMap(\.keyWindow).first
            if var top = window?.rootViewController {
                while let next = top.presentedViewController { top = next }
                if !(top is UIAlertController), !top.isBeingDismissed, !top.isBeingPresented { return top }
            }
            try await Task.sleep(for: .milliseconds(150))
        }
    }
}
