// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// The desktop application's top bar: the File menu, one row of page tabs
/// (Home / Prepare / Preview / Device), the selected one underlined in the
/// accent colour, and the Slice / Print actions on the right.
struct DesktopTopBar<Leading: View>: View {
    @Binding var selection: AppTab
    let onPrint: () -> Void
    @ViewBuilder let leading: Leading

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        HStack(spacing: 0) {
            leading
            ForEach(AppTab.allCases, id: \.self) { tab in
                Button {
                    selection = tab
                } label: {
                    Text(tab.title)
                        .font(.subheadline.weight(selection == tab ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(
                            selection == tab ? DesktopTheme.accentText : Color.white.opacity(0.78)
                        )
                        .padding(.horizontal, sizeClass == .regular ? 18 : 6)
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
                .accessibilityIdentifier("tab.\(tab.rawValue)")
            }
            Spacer(minLength: 4)
            TopBarActions(onPrint: onPrint)
        }
        .padding(.horizontal, sizeClass == .regular ? 8 : 4)
        .frame(maxWidth: .infinity)
        .background(DesktopTheme.barBackground.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle().fill(DesktopTheme.separator).frame(height: 1)
        }
    }
}
