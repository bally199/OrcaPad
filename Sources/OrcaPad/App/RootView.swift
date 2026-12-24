// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// The desktop application's pages, in top-bar order. Prepare is the 3D
/// plate with the printer / filament / process sidebar (desktop "Prepare").
/// Plugins add pages of their own after these.
enum AppTab: Hashable {
    case home
    case prepare
    case preview
    case device
    case plugin(PluginPage)

    static let builtIn: [AppTab] = [.home, .prepare, .preview, .device]

    init?(name: String) {
        guard let tab = Self.builtIn.first(where: { $0.id == name }) else { return nil }
        self = tab
    }

    var id: String {
        if case .plugin(let page) = self { return page.id }
        return title.lowercased()
    }

    var title: String {
        switch self {
        case .plugin(let page): return page.capability
        case .home: return "Home"
        case .prepare: return "Prepare"
        case .preview: return "Preview"
        case .device: return "Device"
        }
    }
}

/// App root: the desktop-style shell — a top bar of pages
/// (Home / Prepare / Preview / Device) over the selected page — with a debug
/// status overlay that is hidden by default and toggled by pressing the
/// Device tab five times in quick succession. Page content is
/// presentation-only; orchestration lives in AppEnvironment.
///
/// The pages still live in a TabView (bar hidden): it keeps each page's
/// state while another is shown and takes hidden pages' Metal views off
/// screen, exactly as before.
struct RootView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selectedTab: AppTab = RootView.initialTab
    @State private var newProjectConfirmation = false
    @State private var preferencesPresented = false
    @State private var aboutPresented = false
    @State private var pluginsPresented = false
    /// The calibration test whose dialog is open.
    @State private var calibration: CalibrationTest?
    /// The app was in the background: plugins may need their sockets back.
    @State private var wasInBackground = false
    @State private var showDebugOverlay = false
    @State private var devicePresses: [Date] = []
    /// Tip of the Day (app.tips): shown ONCE per launch when enabled.
    @AppStorage(TipCatalog.Storage.enabledKey) private var tipsEnabled = true
    @State private var tipsPresented = false
    @State private var didPresentTipsThisLaunch = false
    /// Preferences ▸ Files ▸ autosave interval (minutes,
    /// 0 = off) — drives the interval timer task below.
    @AppStorage("autosave.intervalMinutes") private var autosaveInterval = 5

    /// Presses of the Device tab button needed to toggle the debug overlay,
    /// and the window they must fall within.
    private static let debugTogglePresses = 5
    private static let debugToggleWindow: TimeInterval = 3

    /// The page shown at launch: Home, like the desktop application. A
    /// launch argument (`-orcapad.initialTab prepare`) overrides it — used by
    /// the CI simulator screenshots.
    private static var initialTab: AppTab {
        UserDefaults.standard.string(forKey: "orcapad.initialTab")
            .flatMap(AppTab.init(name:)) ?? .home
    }

    var body: some View {
        VStack(spacing: 0) {
            DesktopTopBar(
                selection: tabSelection, pages: environment.plugins.pages, onPrint: printPlate
            ) {
                FileMenu(
                    onNewProject: { requestNewProject() },
                    onOpenProject: { requestOpenProject($0) },
                    onOpenModel: { importModels([$0]) },
                    onRequest: { request($0) },
                    onCalibrate: { calibration = $0 },
                    onPlugins: { pluginsPresented = true },
                    onPreferences: { preferencesPresented = true },
                    onAbout: { aboutPresented = true }
                )
                if sizeClass == .regular {
                    CalibrationMenu { calibration = $0 }
                }
            }
            TabView(selection: $selectedTab) {
                HomeView(
                    isActive: selectedTab == .home,
                    onNewProject: { requestNewProject() },
                    onOpenProject: { url in requestOpenProject(url) },
                    onImportModels: { urls in importModels(urls) }
                )
                .toolbar(.hidden, for: .tabBar)
                .tabItem { Label("Home", systemImage: "house") }
                .tag(AppTab.home)
                PrepareWorkspace()
                    .toolbar(.hidden, for: .tabBar)
                    .tabItem { Label("Prepare", systemImage: "square.3.layers.3d") }
                    .tag(AppTab.prepare)
                PreviewTabView()
                    .toolbar(.hidden, for: .tabBar)
                    .tabItem { Label("Preview", systemImage: "eye") }
                    .tag(AppTab.preview)
                DeviceTabView()
                    .toolbar(.hidden, for: .tabBar)
                    .tabItem { Label("Device", systemImage: "printer") }
                    .tag(AppTab.device)
                ForEach(environment.plugins.pages) { page in
                    PluginPageView(page: page)
                        .toolbar(.hidden, for: .tabBar)
                        .tabItem { Label(page.capability, systemImage: "puzzlepiece.extension") }
                        .tag(AppTab.plugin(page))
                }
            }
        }
        .background(DesktopTheme.barBackground.ignoresSafeArea())
        .background {
            globalShortcuts
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
        // Desktop accent everywhere a control follows the tint.
        .tint(DesktopTheme.accent)
        .confirmationDialog(
            "Start a new project?",
            isPresented: $newProjectConfirmation,
            titleVisibility: .visible
        ) {
            Button("Discard current plate", role: .destructive) {
                Task { await startNewProject() }
            }
        } message: {
            Text("A new project removes the objects on the plate. Unsaved changes are lost.")
        }
        .alert(
            "Migrate Filament Presets",
            isPresented: Binding(
                get: { environment.presets.legacyFilamentPrompt != nil },
                set: { presented in
                    if !presented {
                        environment.presets.dismissLegacyFilamentPrompt(dontRemind: false)
                    }
                }
            ),
            presenting: environment.presets.legacyFilamentPrompt
        ) { prompt in
            Button("Migrate") {
                Task { await environment.presets.migrateLegacyFilaments() }
            }
            if !prompt.byUser {
                Button("Don't remind me again") {
                    environment.presets.dismissLegacyFilamentPrompt(dontRemind: true)
                }
            }
            Button("Not now", role: .cancel) {
                environment.presets.dismissLegacyFilamentPrompt(dontRemind: false)
            }
        } message: { prompt in
            Text(Self.legacyFilamentMessage(prompt))
        }
        .alert(
            "Migrate Filament Presets",
            isPresented: Binding(
                get: { environment.presets.legacyFilamentNotice != nil },
                set: { presented in
                    if !presented { environment.presets.dismissLegacyFilamentNotice() }
                }
            ),
            presenting: environment.presets.legacyFilamentNotice
        ) { _ in
            Button("OK", role: .cancel) {
                environment.presets.dismissLegacyFilamentNotice()
            }
        } message: { notice in
            Text(notice.message)
        }
        .overlay(alignment: .topLeading) {
            if showDebugOverlay { statusOverlay }
        }
        .overlay(alignment: .top) {
            if let alert = environment.status.alert {
                FailureBanner(alert: alert) {
                    environment.status.dismissAlert(alert.id)
                }
                .padding(.top, 6)
                .padding(.horizontal, 16)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: environment.status.alert)
        .overlay(alignment: .top) {
            if let notice = environment.plugins.notice, environment.status.alert == nil {
                PluginNoticeBanner(notice: notice, store: environment.plugins)
                    .padding(.top, 6)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: environment.plugins.notice)
        .onChange(of: environment.plugins.pages) { _, pages in
            // Its plugin was switched off while its page was shown.
            if case .plugin(let page) = selectedTab, !pages.contains(page) { selectedTab = .device }
        }
        .onChange(of: environment.presets.selection.machine) { previous, name in
            // (Not at launch: the page shows what it showed last time.)
            if !previous.isEmpty { environment.printers.follow(machinePreset: name) }
            environment.plugins.notify("PresetSelected", name: name)
        }
        .onChange(of: environment.printers.selectedName) { _, name in
            environment.plugins.notify("PresetSelected", name: name ?? "")
        }
        .followsAppTheme()
        .onChange(of: environment.presets.printVolume) { _, volume in
            // Machine selection changed the bed: re-derive the plate grid.
            guard let volume else { return }
            Task { await environment.document.syncBed(volume) }
        }
        .onChange(of: environment.slicing.lastOutcome?.jobID) { _, jobID in
            // Desktop swaps the canvas to the preview when a slice finishes;
            // OrcaPad selects the Preview tab (the outcome identity — not
            // the path — drives the reload, so this also covers re-slices).
            if jobID != nil { selectedTab = .preview }
        }
        .onChange(of: selectedTab) {
            // Leaving a page leaves its text field too: a field that kept
            // the focus would take the next typing after its old value.
            PendingEdits.shared.endEditing()
        }
        .onChange(of: scenePhase) { _, phase in
            // Session autosave: best-effort 3MF snapshot before suspension
            // (desktop auto-backup subset; restore happens on next launch).
            if phase == .background {
                wasInBackground = true
                Task { await environment.autosaveSession() }
            } else if phase == .active, wasInBackground {
                wasInBackground = false
                Task { await environment.plugins.resume() }
            }
        }
        // Interval autosave (files.auto-backup): a repeating timer while
        // the app is ACTIVE. The task id re-keys on the interval AND the
        // active flag, so changing the preference or leaving the foreground
        // cancels/pauses it (background = no timer); AppEnvironment decides
        // dirty (revision since last autosave) and idle at each tick.
        .task(id: autosaveTickKey) {
            guard scenePhase == .active, autosaveInterval > 0 else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(60 * autosaveInterval))
                } catch {
                    break  // cancelled: interval or active state changed
                }
                guard !Task.isCancelled else { break }
                await environment.autosaveIfDirty()
            }
        }
        .onOpenURL { url in
            handleOpenURL(url)
        }
        // Tip of the Day: one sheet per launch, only while enabled (the
        // toggle lives in the sheet itself and in the About screen).
        .onAppear {
            if tipsEnabled, !didPresentTipsThisLaunch {
                didPresentTipsThisLaunch = true
                tipsPresented = true
            }
        }
        .sheet(isPresented: $tipsPresented) {
            TipsSheet()
        }
        .sheet(isPresented: $preferencesPresented) { PreferencesScreen() }
        .sheet(isPresented: $aboutPresented) { AboutView() }
        .sheet(isPresented: $pluginsPresented) { PluginsSheet() }
        .sheet(item: Binding(
            get: { environment.document.stepImport.request },
            // Closing it any other way than by its buttons is a cancel.
            set: { if $0 == nil, environment.document.stepImport.request != nil {
                environment.document.stepImport.answer(nil)
            } }
        )) { request in
            StepImportSheet(fileName: request.fileName, importer: environment.document.stepImport)
        }
        .sheet(item: $calibration) { test in
            CalibrationSheet(test: test) { selectedTab = .prepare }
        }
        .confirmationDialog(
            "Open project?",
            isPresented: Binding(
                get: { openInProjectURL != nil },
                set: { if !$0 { openInProjectURL = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Replace current plate", role: .destructive) {
                if let url = openInProjectURL {
                    Task { await openProject(url) }
                }
                openInProjectURL = nil
            }
        } message: {
            Text("Opening a project replaces the objects on the plate and loads the project's printer, filament and process settings. Unsaved changes are lost.")
        }
    }

    /// The interval timer's identity: active state + interval minutes.
    private var autosaveTickKey: String {
        "\(scenePhase == .active)-\(autosaveInterval)"
    }

    // MARK: Open-in from Files / Mail (document types)

    @State private var openInProjectURL: URL?

    /// Models import into the document; 3MF opens as a project (with the
    /// same replace-confirmation the File menu uses).
    private func handleOpenURL(_ url: URL) {
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        guard url.pathExtension.lowercased() == "3mf" else {
            Task {
                selectedTab = .prepare
                if !environment.document.isReady {
                    await environment.bootstrap()
                }
                guard environment.document.isReady else { return }
                let center = environment.document.currentPlateCenter
                    ?? environment.presets.printVolume.map {
                        SIMD2($0.centerX, $0.centerY)
                    }
                    ?? .zero
                await environment.document.importModel(from: url, bedCenter: center)
            }
            return
        }
        if environment.document.scene?.objects.isEmpty == false {
            openInProjectURL = url
        } else {
            Task { await openProject(url) }
        }
    }

    // MARK: Top bar actions

    /// Desktop "Print plate": opens the Device page's send sheet.
    private func printPlate() {
        guard environment.canPrintPlate else { return }
        environment.printRequested = true
        selectedTab = .device
    }

    /// Desktop's GLOBAL shortcuts (Shortcuts.cpp), on every page.
    @ViewBuilder
    private var globalShortcuts: some View {
        Button("New Project") { requestNewProject() }
            .keyboardShortcut("n", modifiers: .command)
        Button("Open Project") { request(.openProject) }
            .keyboardShortcut("o", modifiers: .command)
        Button("Save Project") { request(.saveProject) }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(environment.document.scene?.objects.isEmpty != false)
        Button("Import model") { request(.importModel) }
            .keyboardShortcut("i", modifiers: .command)
        Button("Slice plate") { Task { await environment.slice(allPlates: false) } }
            .keyboardShortcut("r", modifiers: .command)
        Button("Print plate") { printPlate() }
            .keyboardShortcut("g", modifiers: [.command, .shift])
        Button("Preferences") { preferencesPresented = true }
            .keyboardShortcut(",", modifiers: .command)
        Button("Next tab") { stepTab(1) }
            .keyboardShortcut(.tab, modifiers: .control)
        Button("Previous tab") { stepTab(-1) }
            .keyboardShortcut(.tab, modifiers: [.control, .shift])
    }

    private func request(_ request: PlateRequest) {
        selectedTab = .prepare
        environment.plateRequest = request
    }

    private func stepTab(_ step: Int) {
        let tabs = AppTab.builtIn + environment.plugins.pages.map(AppTab.plugin)
        guard let index = tabs.firstIndex(of: selectedTab) else { return }
        selectedTab = tabs[(index + step + tabs.count) % tabs.count]
    }

    // MARK: Home page actions

    /// Home ▸ New project: confirm first when the plate holds objects.
    private func requestNewProject() {
        if environment.document.scene?.objects.isEmpty == false {
            newProjectConfirmation = true
        } else {
            Task { await startNewProject() }
        }
    }

    private func startNewProject() async {
        await environment.document.newProject(bed: environment.presets.printVolume)
        environment.plugins.notify("NewProject")
        selectedTab = .prepare
    }

    /// Home ▸ Open project / a recent project: same replace-confirmation as
    /// Open-in and the File menu.
    private func requestOpenProject(_ url: URL) {
        if environment.document.scene?.objects.isEmpty == false {
            openInProjectURL = url
        } else {
            Task { await openProject(url) }
        }
    }

    /// Home ▸ Import model / a recent model: sequential imports onto the
    /// working plate (one undo step each), then show the plate.
    private func importModels(_ urls: [URL]) {
        Task {
            selectedTab = .prepare
            if !environment.document.isReady {
                await environment.bootstrap()
            }
            guard environment.document.isReady else { return }
            for url in urls {
                let center = environment.document.currentPlateCenter
                    ?? environment.presets.printVolume.map {
                        SIMD2($0.centerX, $0.centerY)
                    }
                    ?? .zero
                await environment.document.importModel(from: url, bedCenter: center)
            }
        }
    }

    private func openProject(_ url: URL) async {
        selectedTab = .prepare
        await environment.openProject(url)
        environment.plugins.notify("ProjectOpened", name: url.lastPathComponent)
        if let volume = environment.presets.printVolume {
            await environment.document.syncBed(volume)
        }
    }

    /// SwiftUI calls the setter on every tab-button press, including
    /// re-presses of the already selected tab — that is what lets repeated
    /// Device presses be counted.
    private var tabSelection: Binding<AppTab> {
        Binding(
            get: { selectedTab },
            set: { newTab in
                if newTab == .device { registerDevicePress() }
                selectedTab = newTab
            }
        )
    }

    private func registerDevicePress() {
        let now = Date()
        devicePresses = devicePresses.filter {
            now.timeIntervalSince($0) <= Self.debugToggleWindow
        } + [now]
        if devicePresses.count >= Self.debugTogglePresses {
            devicePresses.removeAll()
            showDebugOverlay.toggle()
        }
    }

    /// Failure banner: every typed failure reaches the user, not only the
    /// hidden debug overlay and os_log.
    private struct FailureBanner: View {
        let alert: StatusAlert
        let dismiss: () -> Void

        var body: some View {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                VStack(alignment: .leading, spacing: 2) {
                    Text(alert.subsystem.rawValue.capitalized)
                        .font(.caption.weight(.semibold))
                    Text(alert.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            .padding(12)
            .frame(maxWidth: 560)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.red.opacity(0.45)))
        }
    }

    private var statusOverlay: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("OrcaPad · debug")
                .font(.caption.weight(.semibold))
            ForEach(environment.status.visibleEntries) { entry in
                Text(entry.text)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(entry.subsystem == .slice ? 3 : 2)
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .padding(12)
        .allowsHitTesting(false)
    }
}

extension RootView {
    /// Desktop's prompt (GUI_App::check_legacy_user_filament_presets), with
    /// the menu path OrcaPad uses.
    static func legacyFilamentMessage(_ prompt: PresetStore.LegacyFilamentPrompt) -> String {
        var message = "OrcaSlicer 2.5.0 restructured many system filament presets to fix incorrect " +
            "profiles and prepare for future features. As a result, the presets below no longer " +
            "show on some printers they were made for. This is a one-time fix.\n\n" +
            "Add those printers back to your presets now? Your presets are backed up first. " +
            "You can also do this later from File > Migrate Filament Presets.\n"
        for legacy in prompt.presets {
            message += "\n\(legacy.preset) (based on \(legacy.parent))"
            for printer in legacy.printers {
                message += "\n    \(printer)"
            }
        }
        return message
    }
}
