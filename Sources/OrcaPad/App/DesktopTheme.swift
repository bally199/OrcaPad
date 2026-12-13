// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// Desktop-OrcaSlicer look for the app shell: the dark panel greys and the
/// teal accent of the desktop application's dark theme, plus the shell's
/// fixed metrics. Feature views keep their own styling until they are moved
/// onto the desktop layout one by one.
enum DesktopTheme {
    /// OrcaSlicer's accent teal (#009688).
    static let accent = Color(red: 0.0, green: 150.0 / 255.0, blue: 136.0 / 255.0)
    /// A lighter teal for accent-coloured text on the dark bars.
    static let accentText = Color(red: 77.0 / 255.0, green: 182.0 / 255.0, blue: 172.0 / 255.0)
    static let barBackground = Color(red: 43.0 / 255.0, green: 43.0 / 255.0, blue: 47.0 / 255.0)
    static let panelBackground = Color(red: 43.0 / 255.0, green: 43.0 / 255.0, blue: 47.0 / 255.0)
    static let cardBackground = Color(red: 56.0 / 255.0, green: 56.0 / 255.0, blue: 61.0 / 255.0)
    static let canvasBackground = Color(red: 38.0 / 255.0, green: 38.0 / 255.0, blue: 42.0 / 255.0)
    static let separator = Color(red: 60.0 / 255.0, green: 60.0 / 255.0, blue: 66.0 / 255.0)

    static let topBarHeight: CGFloat = 48
    static let sidebarWidth: CGFloat = 340
}
