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

    private(set) var isEditing = false
    /// The sidebar's place in the window, kept by PrepareWorkspace.
    @ObservationIgnored var sidebarFrame: CGRect = .zero

    /// A hardware keyboard shows a strip of this height at most.
    private static let stripHeight: CGFloat = 120

    func keyboardWillShow(_ notification: Notification) {
        let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        guard let end, end.height > Self.stripHeight,
              let field = UIResponder.currentFirst as? UIView,
              let window = field.window,
              // A sheet's own fields leave the page under it alone.
              window.rootViewController?.presentedViewController == nil
        else {
            isEditing = false
            return
        }
        let frame = field.convert(field.bounds, to: window)
        isEditing = sidebarFrame.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    func keyboardWillHide() {
        isEditing = false
    }

    /// Brings the field back into view once the sidebar has its new size.
    func keyboardDidShow() {
        guard isEditing, let field = UIResponder.currentFirst as? UIView else { return }
        var ancestor = field.superview
        while let view = ancestor {
            // The text field scrolls its own text: skip up to a real list.
            if let list = view as? UIScrollView, list.bounds.height > 60 {
                let row = field.convert(field.bounds, to: list).insetBy(dx: 0, dy: -24)
                list.scrollRectToVisible(row, animated: true)
                return
            }
            ancestor = view.superview
        }
    }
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
                Task { field.selectAll(nil) }
            default:
                break
            }
        }
    }
}
