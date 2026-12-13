// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// The desktop application's top-right primary action: "Slice plate", with
/// "Slice all plates" in its menu, and progress plus cancel while a slice
/// runs. Same SliceService entry points as every other slice control.
struct TopBarSliceButton: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var cannotSlice: Bool {
        environment.document.scene?.objects.isEmpty != false
            || environment.document.isBusy
            || environment.presets.isSelecting
            || !environment.presets.isReady
    }

    var body: some View {
        if environment.slicing.isSlicing {
            Button {
                environment.slicing.cancel()
            } label: {
                HStack(spacing: 6) {
                    ProgressView(
                        value: Double(environment.slicing.progress?.percent ?? 0),
                        total: 100
                    )
                    .frame(width: sizeClass == .regular ? 90 : 48)
                    Image(systemName: "xmark.circle.fill")
                }
                .frame(height: 36)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel slicing")
        } else {
            Menu {
                Button {
                    slice(allPlates: false)
                } label: {
                    Label("Slice plate", systemImage: "scissors")
                }
                if environment.document.plates.count > 1 {
                    Button {
                        slice(allPlates: true)
                    } label: {
                        Label("Slice all plates", systemImage: "square.stack.3d.up.fill")
                    }
                }
            } label: {
                Text(sizeClass == .regular ? "Slice plate" : "Slice")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, sizeClass == .regular ? 18 : 12)
                    .frame(height: 36)
                    .background(DesktopTheme.accent, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(RoundedRectangle(cornerRadius: 7))
            } primaryAction: {
                slice(allPlates: false)
            }
            .disabled(cannotSlice)
            .opacity(cannotSlice ? 0.45 : 1)
        }
    }

    private func slice(allPlates: Bool) {
        Task {
            if allPlates {
                await environment.slicing.runAll(
                    document: environment.document, presets: environment.presets)
            } else {
                await environment.slicing.run(
                    document: environment.document, presets: environment.presets)
            }
        }
    }
}
