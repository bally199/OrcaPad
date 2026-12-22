// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI
import UIKit

/// Whether the on-screen keyboard is up for a field of the settings
/// sidebar. It covers half the screen, so the sidebar then gives its room to
/// the settings: the desktop layout has no counterpart to copy here.
@MainActor
@Observable
final class SidebarKeyboard {
    static let shared = SidebarKeyboard()

    /// The keyboard is on screen for a field that sits in the sidebar.
    var isEditing: Bool { keyboardUp && focusedField != nil }

    private var keyboardUp = false
    private var focusedField: UUID?

    /// A hardware keyboard shows a strip of this height at most.
    private static let stripHeight: CGFloat = 120

    func fieldFocused(_ id: UUID) { focusedField = id }
    func fieldBlurred(_ id: UUID) { if focusedField == id { focusedField = nil } }

    func keyboardWillShow(_ notification: Notification) {
        let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        keyboardUp = (end?.height ?? 0) > Self.stripHeight
    }

    func keyboardWillHide() { keyboardUp = false }

    /// Brings the field back into view once the sidebar has its new size.
    func revealField() {
        guard isEditing, let field = UIResponder.currentFirst as? UIView else { return }
        var ancestor = field.superview
        while let view = ancestor {
            // The text field scrolls its own text: skip up to a real list.
            if let list = view as? UIScrollView, list.bounds.height > 60 {
                let row = field.convert(field.bounds, to: list).insetBy(dx: 0, dy: -24)
                // Not animated: the list is still settling into its new
                // size, and the two motions never come to an end.
                list.scrollRectToVisible(row, animated: false)
                return
            }
            ancestor = view.superview
        }
    }
}

extension EnvironmentValues {
    /// Set on the settings sidebar, for its text fields.
    @Entry var inSettingsSidebar = false
}

extension UIResponder {
    private static weak var found: UIResponder?

    /// The responder the keyboard types into.
    static var currentFirst: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(
            #selector(UIResponder.reportFirst), to: nil, from: nil, for: nil)
        return found
    }

    @objc private func reportFirst() { UIResponder.found = self }
}

/// Number fields start with their value selected, as when tabbing into one on
/// the desktop: typing replaces it.
struct SelectsNumbersOnFocus: ViewModifier {
    func body(content: Content) -> some View {
        content.onReceive(
            NotificationCenter.default.publisher(
                for: UITextField.textDidBeginEditingNotification)
        ) { notification in
            guard let field = notification.object as? UITextField else { return }
            switch field.keyboardType {
            case .numbersAndPunctuation, .numberPad, .decimalPad:
                // After the tap has placed its caret.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    if field.isFirstResponder { field.selectAll(nil) }
                }
            default:
                break
            }
        }
    }
}
