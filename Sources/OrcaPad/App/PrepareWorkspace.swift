// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// The desktop Prepare page: the printer / filament / process sidebar next
/// to the 3D plate. On a regular-width screen (iPad) the sidebar sits to the
/// left of the canvas like the desktop application; on a compact one
/// (iPhone) there is no room beside the canvas, so the same sidebar becomes
/// a pull-up panel under it.
///
/// Both arrangements place the SAME two views through one layout, so
/// rotating or resizing never rebuilds the plate or the settings.
struct PrepareWorkspace: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var panelLevel: PanelLevel = .half
    private var keyboard: SidebarKeyboard { .shared }

    /// Compact-width panel heights (collapsed shows only the handle).
    enum PanelLevel: CaseIterable {
        case collapsed, half, full

        var fraction: CGFloat {
            switch self {
            case .collapsed: return 0
            case .half: return 0.45
            case .full: return 0.85
            }
        }

        var larger: PanelLevel {
            switch self {
            case .collapsed: return .half
            case .half, .full: return .full
            }
        }

        var smaller: PanelLevel {
            switch self {
            case .full: return .half
            case .half, .collapsed: return .collapsed
            }
        }
    }

    private static let handleHeight: CGFloat = 30

    private var isRegular: Bool { sizeClass == .regular }

    var body: some View {
        WorkspaceLayout(
            regular: isRegular,
            sidebarWidth: DesktopTheme.sidebarWidth,
            // Typing on a phone: the keyboard leaves room for the settings
            // or the plate, not both.
            panelFraction: keyboard.isEditing ? 1 : panelLevel.fraction,
            panelMinimum: Self.handleHeight
        ) {
            sidebar
                .environment(\.inSettingsSidebar, true)
                // The plate's bars need more height than a raised panel
                // leaves: they go under the panel, not over it.
                .zIndex(1)
            PlateTabView()
                // The keyboard slides over the plate instead of squeezing it.
                .ignoresSafeArea(isRegular && keyboard.isEditing ? .keyboard : [], edges: .bottom)
                .opacity(!isRegular && keyboard.isEditing ? 0 : 1)
        }
        .background(DesktopTheme.canvasBackground)
        .animation(.snappy, value: panelLevel)
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { keyboard.keyboardWillShow($0) }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardDidShowNotification)) { _ in
                // Once the sidebar has taken its new size.
                Task { @MainActor in keyboard.revealField() }
            }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { _ in keyboard.keyboardWillHide() }
        .modifier(SelectsNumbersOnFocus())
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            if !isRegular { handle }
            PrepareTabView()
                .opacity(!isRegular && panelLevel == .collapsed ? 0 : 1)
        }
        .background(DesktopTheme.panelBackground.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: isRegular ? .trailing : .top) {
            Rectangle()
                .fill(DesktopTheme.separator)
                .frame(width: isRegular ? 1 : nil, height: isRegular ? nil : 1)
        }
        // The settings scroll on under the home indicator, so the bottom
        // edge stays open; the other three clip a collapsing panel.
        .clipShape(OpenBottom())
    }

    /// Pull-up handle (compact width): tap toggles collapsed/half, a drag up
    /// or down steps one level.
    private var handle: some View {
        Capsule()
            .fill(Color.white.opacity(0.35))
            .frame(width: 40, height: 5)
            .frame(maxWidth: .infinity)
            .frame(height: Self.handleHeight)
            .contentShape(Rectangle())
            .onTapGesture {
                panelLevel = panelLevel == .collapsed ? .half : .collapsed
            }
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { value in
                        if value.translation.height < -24 {
                            panelLevel = panelLevel.larger
                        } else if value.translation.height > 24 {
                            panelLevel = panelLevel.smaller
                        }
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("Settings panel")
            .accessibilityHint("Tap to show or hide the printer, filament and process settings")
            .accessibilityAddTraits(.isButton)
    }
}

private struct OpenBottom: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + 60))
    }
}

/// Places exactly two subviews, [sidebar, canvas]: side by side when
/// `regular`, otherwise the canvas on top and the sidebar as a bottom panel
/// taking `panelFraction` of the height (never less than `panelMinimum`).
private struct WorkspaceLayout: Layout {
    var regular: Bool
    var sidebarWidth: CGFloat
    var panelFraction: CGFloat
    var panelMinimum: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        guard subviews.count == 2 else { return }
        let sidebar = subviews[0]
        let canvas = subviews[1]
        if regular {
            let width = min(sidebarWidth, bounds.width / 2)
            sidebar.place(
                at: bounds.origin,
                proposal: ProposedViewSize(width: width, height: bounds.height))
            canvas.place(
                at: CGPoint(x: bounds.minX + width, y: bounds.minY),
                proposal: ProposedViewSize(width: bounds.width - width, height: bounds.height))
        } else {
            let height = min(
                max(bounds.height * panelFraction, panelMinimum), bounds.height)
            canvas.place(
                at: bounds.origin,
                proposal: ProposedViewSize(width: bounds.width, height: bounds.height - height))
            sidebar.place(
                at: CGPoint(x: bounds.minX, y: bounds.maxY - height),
                proposal: ProposedViewSize(width: bounds.width, height: height))
        }
    }
}
