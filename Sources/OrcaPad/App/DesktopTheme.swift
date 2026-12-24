// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Metal
import SwiftUI
import UIKit

/// Preferences ▸ General ▸ Theme.
enum AppTheme: String, CaseIterable, Identifiable {
    case dark = "Dark"
    case light = "Light"
    case system = "Automatic"

    static let key = "app.theme"

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .dark: .dark
        case .light: .light
        case .system: nil
        }
    }
}

private struct FollowsAppTheme: ViewModifier {
    @AppStorage(AppTheme.key) private var theme = AppTheme.dark

    func body(content: Content) -> some View {
        content.preferredColorScheme(theme.colorScheme)
    }
}

extension View {
    /// The theme chosen in Preferences; also needed on a sheet that is open
    /// while it changes.
    func followsAppTheme() -> some View { modifier(FollowsAppTheme()) }
}

/// Desktop-OrcaSlicer look for the app shell: the panel greys of the desktop
/// application's two themes and its teal accent, plus the shell's fixed
/// metrics.
enum DesktopTheme {
    private static func color(
        light: (Double, Double, Double), dark: (Double, Double, Double)
    ) -> Color {
        Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .light ? light : dark
            return UIColor(
                red: value.0 / 255, green: value.1 / 255, blue: value.2 / 255, alpha: 1)
        })
    }

    /// OrcaSlicer's accent teal (#009688).
    static let accent = Color(red: 0.0, green: 150.0 / 255.0, blue: 136.0 / 255.0)
    /// Accent-coloured text: lighter on the dark panels.
    static let accentText = color(light: (0, 137, 123), dark: (77, 182, 172))
    /// The same on the top bar, which is dark in both themes.
    static let topBarAccentText = Color(red: 77.0 / 255.0, green: 182.0 / 255.0, blue: 172.0 / 255.0)
    /// Desktop's top bar keeps its dark grey and white text in light mode.
    static let topBarBackground = color(light: (38, 46, 48), dark: (43, 43, 47))
    static let barBackground = color(light: (255, 255, 255), dark: (43, 43, 47))
    static let panelBackground = color(light: (255, 255, 255), dark: (43, 43, 47))
    /// Panels floating over the 3D canvas. Not a blurred material: the plate's
    /// edge shows through that as a smear, most of all in the light theme.
    static let overlayBackground = panelBackground.opacity(0.92)
    static let cardBackground = color(light: (238, 238, 238), dark: (56, 56, 61))
    static let canvasBackground = color(light: (240, 240, 240), dark: (38, 38, 42))
    /// Edit fields, with a thin frame; darker than a dark panel.
    static let fieldBackground = color(light: (255, 255, 255), dark: (31, 31, 34))
    static let fieldBorder = color(light: (206, 206, 206), dark: (74, 74, 82))
    static let separator = color(light: (219, 219, 219), dark: (60, 60, 66))
    /// Text of controls that are not chosen.
    static let quietText = color(light: (107, 107, 107), dark: (196, 196, 197))
    /// A pull handle, a thumbnail's backdrop, a swatch's rim.
    static let outline = color(light: (172, 172, 172), dark: (118, 118, 121))

    /// 3D canvas background (desktop DEFAULT_BG_LIGHT_COLOR and _DARK).
    static func canvasClearColor(_ scheme: ColorScheme) -> MTLClearColor {
        scheme == .light
            ? MTLClearColor(red: 0.906, green: 0.906, blue: 0.906, alpha: 1)
            : MTLClearColor(red: 0.329, green: 0.329, blue: 0.353, alpha: 1)
    }
    static let canvasClear = color(light: (231, 231, 231), dark: (84, 84, 90))

    static let topBarHeight: CGFloat = 48
    static let sidebarWidth: CGFloat = 350
}
