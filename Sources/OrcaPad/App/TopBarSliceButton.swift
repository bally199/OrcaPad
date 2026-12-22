// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// The desktop application's top-right actions: "Slice plate" (with "Slice
/// all plates" in its menu, and progress plus cancel while a slice runs) and
/// "Print plate", available only while the sliced G-code still matches the
/// plate and the settings. A narrow bar has room for one of them: it offers
/// Slice until the plate is sliced, then Print.
struct TopBarActions: View {
    let onPrint: () -> Void

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var isRegular: Bool { sizeClass == .regular }

    private var cannotSlice: Bool {
        environment.document.scene?.objects.isEmpty != false
            || environment.document.isBusy
            || environment.presets.isSelecting
            || !environment.presets.isReady
    }

    var body: some View {
        let ready = environment.canPrintPlate
        HStack(spacing: 8) {
            if environment.slicing.isSlicing {
                progressButton
            } else if isRegular || !ready {
                sliceMenu(prominent: !ready)
            }
            if isRegular {
                printButton(ready: ready)
            } else if ready, !environment.slicing.isSlicing {
                compactPrintMenu
            }
        }
    }

    private var progressButton: some View {
        Button {
            environment.slicing.cancel()
        } label: {
            HStack(spacing: 6) {
                ProgressView(
                    value: Double(environment.slicing.progress?.percent ?? 0), total: 100
                )
                .frame(width: isRegular ? 90 : 44)
                Image(systemName: "xmark.circle.fill")
            }
            .frame(height: 36)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Cancel slicing")
    }

    @ViewBuilder
    private var sliceItems: some View {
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
    }

    private func sliceMenu(prominent: Bool) -> some View {
        Menu {
            sliceItems
        } label: {
            face(isRegular ? "Slice plate" : "Slice", prominent: prominent)
        } primaryAction: {
            slice(allPlates: false)
        }
        .disabled(cannotSlice)
        .opacity(cannotSlice ? 0.45 : 1)
        .accessibilityIdentifier("action.slice")
    }

    private func printButton(ready: Bool) -> some View {
        Button(action: onPrint) {
            face("Print plate", prominent: ready)
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .opacity(ready ? 1 : 0.45)
        .accessibilityIdentifier("action.print")
    }

    private var compactPrintMenu: some View {
        Menu {
            Button(action: onPrint) {
                Label("Print plate", systemImage: "printer")
            }
            sliceItems
        } label: {
            face("Print", prominent: true)
        } primaryAction: {
            onPrint()
        }
        .accessibilityIdentifier("action.print")
    }

    private func face(_ title: String, prominent: Bool) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(Color.white.opacity(prominent ? 1 : 0.9))
            .padding(.horizontal, isRegular ? 18 : 12)
            .frame(height: 36)
            .background(
                prominent ? DesktopTheme.accent : Color.clear,
                in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Color.white.opacity(prominent ? 0 : 0.35), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 7))
    }

    private func slice(allPlates: Bool) {
        Task { await environment.slice(allPlates: allPlates) }
    }
}
