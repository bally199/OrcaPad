// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// The text field being edited, if any. The desktop application applies a
/// typed value as soon as the field loses the focus; on a touch screen a tap
/// on a button leaves the focus where it is, so an action that consumes the
/// values (slice, save, export) first applies the open edit through here.
@MainActor
final class PendingEdits {
    static let shared = PendingEdits()

    private var active: (id: UUID, commit: @MainActor () -> Void)?

    func begin(id: UUID, commit: @escaping @MainActor () -> Void) {
        active = (id, commit)
    }

    /// Ends the edit of `id`; true when it was the open one.
    @discardableResult
    func end(id: UUID) -> Bool {
        guard active?.id == id else { return false }
        active = nil
        return true
    }

    /// Applies the open edit. The field keeps the focus.
    func commitActive() {
        active?.commit()
    }

    /// Takes the focus from whatever has it, which applies its value.
    func endEditing() {
        UIResponder.currentFirst?.resignFirstResponder()
    }
}

/// Applies a text field's draft when it loses the focus, and when the field
/// goes away while still focused (a scrolled-off row, a page switch).
private struct CommitsOnBlur: ViewModifier {
    let whenRemoved: Bool
    let commit: @MainActor () -> Void

    @Environment(\.inSettingsSidebar) private var inSidebar
    /// A sheet opened from the sidebar has room of its own.
    @Environment(\.isPresented) private var inSheet
    @FocusState private var focused: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .onChange(of: focused) { _, isFocused in
                if isFocused {
                    PendingEdits.shared.begin(id: id, commit: commit)
                    if inSidebar, !inSheet { SidebarKeyboard.shared.fieldFocused(id) }
                } else {
                    SidebarKeyboard.shared.fieldBlurred(id)
                    if PendingEdits.shared.end(id: id) { commit() }
                }
            }
            .onDisappear {
                SidebarKeyboard.shared.fieldBlurred(id)
                if PendingEdits.shared.end(id: id), whenRemoved { commit() }
            }
    }
}

extension View {
    /// Desktop text-field behaviour: leaving the field applies its value.
    func commitsOnBlur(
        whenRemoved: Bool = true, _ commit: @escaping @MainActor () -> Void
    ) -> some View {
        modifier(CommitsOnBlur(whenRemoved: whenRemoved, commit: commit))
    }

    /// Keeps a bar inside a scroll view readable: newer systems blur
    /// scrolling content near the edge of the safe area, which is meant for
    /// content passing under a system bar and smears a fixed toolbar.
    @ViewBuilder
    func withoutScrollEdgeEffect() -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectHidden(true, for: .all)
        } else {
            self
        }
    }
}
