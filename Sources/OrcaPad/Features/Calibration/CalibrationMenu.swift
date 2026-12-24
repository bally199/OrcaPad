// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// Desktop's Calibration menu, beside File in the top bar.
struct CalibrationMenu: View {
    let onSelect: (CalibrationTest) -> Void

    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        Menu {
            CalibrationMenuItems(onSelect: onSelect)
        } label: {
            HStack(spacing: 3) {
                Text("Calibration")
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.white.opacity(0.9))
            .padding(.horizontal, 14)
            .frame(height: DesktopTheme.topBarHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(environment.document.isBusy)
        .accessibilityIdentifier("menu.calibration")
    }
}

/// The entries, also a submenu of File where the bar has no room.
struct CalibrationMenuItems: View {
    let onSelect: (CalibrationTest) -> Void

    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        Group {
            item(.temperature)
            item(.maxFlowrate)
            item(.pressureAdvance)
            item(.flowRatio)
            item(.retraction)
            item(.cornering)
            Menu("Input Shaping") {
                item(.shapingFrequency)
                item(.shapingDamping)
            }
            item(.vfa)
        }
        // Without a printer there is nothing to calibrate.
        .disabled(!environment.presets.hasListedMachine || environment.presets.isEngineBusy)
        if let guide = CalibrationTest.overview {
            Link(destination: guide) {
                Label("Calibration Guide", systemImage: "book")
            }
        }
    }

    private func item(_ test: CalibrationTest) -> some View {
        Button(test.menuTitle) { onSelect(test) }
    }
}
