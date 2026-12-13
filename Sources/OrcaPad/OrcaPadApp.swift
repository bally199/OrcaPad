// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

@main
struct OrcaPadApp: App {
    @State private var environment = AppEnvironment()

    var body: some Scene {
        WindowGroup {
            LandscapePreview { RootView() }
                .environment(environment)
                .task { await environment.bootstrap() }
        }
    }
}

/// CI screenshots only (`-orcapad.previewLandscape YES`): lays the whole
/// app out with the screen's sides swapped and turns it a quarter, so a
/// portrait simulator shows the landscape layout. The simulator cannot be
/// rotated from the command line and iPadOS ignores orientation requests
/// from an app that supports every orientation. Without the launch
/// argument the content is passed through untouched.
private struct LandscapePreview<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        if UserDefaults.standard.bool(forKey: "orcapad.previewLandscape") {
            GeometryReader { geometry in
                content
                    .frame(width: geometry.size.height, height: geometry.size.width)
                    .rotationEffect(.degrees(-90))
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .ignoresSafeArea()
        } else {
            content
        }
    }
}
