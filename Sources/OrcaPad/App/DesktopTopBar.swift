// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// The desktop application's top bar: one row of page tabs
/// (Home / Prepare / Preview / Device), the selected one underlined in the
/// accent colour, and the Slice action on the right. Replaces the
/// phone-style bottom tab bar.
struct DesktopTopBar: View {
    @Binding var selection: AppTab
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases, id: \.self) { tab in
                Button {
                    selection = tab
                } label: {
                    Text(tab.title)
                        .font(.subheadline.weight(selection == tab ? .semibold : .regular))
                        .foregroundStyle(
                            selection == tab ? DesktopTheme.accentText : Color.white.opacity(0.78)
                        )
                        .padding(.horizontal, sizeClass == .regular ? 18 : 10)
                        .frame(height: DesktopTheme.topBarHeight)
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(selection == tab ? DesktopTheme.accent : Color.clear)
                                .frame(height: 3)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
            Spacer(minLength: 4)
            TopBarSliceButton()
                .padding(.trailing, 4)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .background(DesktopTheme.barBackground.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle().fill(DesktopTheme.separator).frame(height: 1)
        }
    }
}
