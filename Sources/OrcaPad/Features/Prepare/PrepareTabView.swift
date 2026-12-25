// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import OrcaBridge
import SwiftUI
import UniformTypeIdentifiers

/// Prepare tab (desktop parity): printer and filament presets with their
/// settings screens, the process preset with its desktop pages inline
/// (Quality / Strength / Speed / Support / Multimaterial / Others), a
/// Simple/Advanced/Expert filter, and the Slice action in the toolbar.
struct PrepareTabView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.openURL) private var openURL
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Desktop Process header: the preset's settings, or per-object ones.
    enum ProcessScope: String, CaseIterable {
        case global = "Global"
        case objects = "Objects"
    }
    @State private var processScope: ProcessScope = .global
    /// The process page shown in the sidebar (nil = the first page).
    @State private var activePage: String?
    /// Printer / filament settings are edited in their own sheet (desktop:
    /// the edit-preset dialog). nil while that sheet is closed.
    @State private var editingKind: PresetKind?
    @State private var editorPage: String?
    @State private var expandedKind: PresetKind?
    /// The preset combo (printer / process) whose list is open.
    @State private var comboKind: PresetKind?
    /// The filament slot whose preset list is open.
    @State private var comboSlot: Int?
    /// The filament slot whose colour is being edited.
    @State private var colourSlot: Int?
    @State private var flushPresented = false
    @State private var compareKind: PresetKind = .process
    /// Desktop Preferences parity: hide incompatible presets GLOBALLY.
    @AppStorage("presets.filterCompatible") private var filterCompatible = true
    @State private var setupPresented = false
    /// Per-kind mode memory (user spec: simple for printer, advanced for
    /// process, remembered across switches). Persisted per kind through
    /// @AppStorage — the Preferences screen binds the SAME keys, so a
    /// change there re-levels the open pages live.
    @AppStorage("prepare.mode.machine") private var machineMode =
        SettingsModeFilter.simple.rawValue
    @AppStorage("prepare.mode.filament") private var filamentMode =
        SettingsModeFilter.simple.rawValue
    @AppStorage("prepare.mode.process") private var processMode =
        SettingsModeFilter.simple.rawValue

    private func mode(for kind: PresetKind) -> SettingsModeFilter {
        let raw: String
        switch kind {
        case .machine: raw = machineMode
        case .filament: raw = filamentMode
        case .process: raw = processMode
        }
        return SettingsModeFilter(rawValue: raw) ?? .simple
    }

    @State private var search = ""
    /// Desktop UnsavedChangesDialog: a selection waiting for a decision
    /// about the modified preset it would replace.
    @State private var pendingSelection: PendingSelection?
    @State private var importPresetPresented = false
    @State private var importBundlePresented = false
    /// Legacy desktop config INI import (prepare config import).
    @State private var importIniPresented = false
    /// Bed shape editor (prepare bed-shape), from the printer page.
    @State private var bedShapePresented = false
    /// App preferences (0.18 flagship), from the pill's gear.
    @State private var preferencesPresented = false
    /// Board cycle-0.16: compare-presets sheet for the ACTIVE kind.
    @State private var comparePresented = false
    /// Board §wave-b/2: auto re-slice on document changes (persisted —
    /// desktop "slice automatically" preference parity).
    @AppStorage("slice.auto") private var autoSlice = false

    private struct PendingSelection: Identifiable {
        let kind: PresetKind
        let name: String
        let modified: Int
        var id: String { "\(kind.rawValue)|\(name)" }
    }

    private var presets: PresetStore { environment.presets }

    var body: some View {
        NavigationStack {
            Group {
                switch presets.phase {
                case .idle, .loading:
                    ProgressView("loading presets…")
                case .failed(let failure):
                    ContentUnavailableView {
                        Label("Presets unavailable", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(failure.localizedDescription)
                    } actions: {
                        Button("Retry") { Task { await presets.load() } }
                    }
                case .ready:
                    editor
                }
            }
            .navigationTitle("Prepare")
                .toolbar(.hidden, for: .navigationBar)
            .confirmationDialog(
                "Unsaved changes",
                isPresented: unsavedChangesPresented(inEditor: false),
                titleVisibility: .visible,
                presenting: pendingSelection
            ) { pending in
                unsavedChangesActions(pending)
            } message: { pending in
                unsavedChangesMessage(pending)
            }
        }
        // Auto-slice observation (board §wave-b/2): re-keyed on every
        // document revision and on the toggle itself; SliceService debounces
        // through this task's cancellation. Lives with the toggle: leaving
        // the Prepare tab cancels a pending auto-slice (a deliberate,
        // documented scope — not a background daemon).
        .task(id: autoSliceTaskKey) {
            guard autoSlice else { return }
            await environment.slicing.autoSlice(
                document: environment.document, presets: presets)
        }
    }

    /// The observation key: revision + toggle state (flipping the toggle on
    /// evaluates the current revision immediately).
    private var autoSliceTaskKey: String {
        "\(autoSlice)-\(environment.document.scene?.revision.rawValue ?? 0)"
    }

    // MARK: Editor

    private var isRegular: Bool { sizeClass == .regular }
    /// The keyboard is up for a field here: the fixed blocks make way.
    private var typesInSidebar: Bool { isRegular && SidebarKeyboard.shared.isEditing }

    /// The desktop sidebar: Printer, Filament and Process blocks, then the
    /// process settings. On a regular width the three blocks stay put and
    /// only the settings scroll; on a compact width (the pull-up panel)
    /// everything scrolls together so the settings are not squeezed out.
    private var editor: some View {
        Group {
            if processScope == .objects {
                VStack(spacing: 0) {
                    // The narrow panel has no room for the other blocks here.
                    if isRegular { sidebarHeader.modifier(HeaderInsets()) } else {
                        processBlock.modifier(HeaderInsets())
                    }
                    SidebarObjectsView()
                }
            } else if isRegular {
                VStack(spacing: 0) {
                    sidebarHeader.modifier(HeaderInsets())
                    settingsList(includeHeader: false)
                }
            } else {
                settingsList(includeHeader: true)
            }
        }
        .background(DesktopTheme.panelBackground)
        .sheet(isPresented: $setupPresented) {
            SetupWizardSheet(presets: presets)
        }
        .sheet(isPresented: $comparePresented) {
            ComparePresetsSheet(presets: presets, kind: compareKind)
        }
        .sheet(isPresented: $preferencesPresented) {
            PreferencesScreen()
        }
        .sheet(isPresented: Binding(
            get: { editingKind != nil },
            set: { if !$0 { editingKind = nil } }
        )) {
            presetEditorSheet
        }
        .sheet(isPresented: Binding(
            get: { colourSlot != nil },
            set: { if !$0 { colourSlot = nil } }
        )) {
            if let slot = colourSlot, presets.filamentSlots.indices.contains(slot) {
                FilamentColourPicker(initial: presets.filamentSlots[slot].colour) { colour in
                    Task { await presets.setFilamentColour(slot: slot, colour: colour) }
                }
                .presentationDetents([.medium])
            }
        }
        .sheet(isPresented: $flushPresented) {
            FlushingVolumesSheet(
                slots: presets.filamentSlots,
                editedMatrix: presets.editedConfigs[.machine]?["flush_volumes_matrix"],
                editedMultiplier: presets.editedConfigs[.machine]?["flush_multiplier"],
                onApply: { matrix, multiplier in
                    Task {
                        await presets.setValue(
                            kind: .machine, key: "flush_volumes_matrix",
                            serializedValue: matrix
                        )
                        await presets.setValue(
                            kind: .machine, key: "flush_multiplier",
                            serializedValue: multiplier
                        )
                    }
                }
            )
        }
        .fileImporter(
            isPresented: $importPresetPresented,
            allowedContentTypes: [.json],
            onCompletion: { result in
                if case .success(let url) = result {
                    Task { await presets.importPreset(at: url) }
                }
            }
        )
        .fileImporter(
            isPresented: $importBundlePresented,
            allowedContentTypes: [.json],
            onCompletion: { result in
                if case .success(let url) = result {
                    Task { await presets.importBundle(at: url) }
                }
            }
        )
        .fileImporter(
            isPresented: $importIniPresented,
            allowedContentTypes: Self.iniTypes,
            onCompletion: { result in
                if case .success(let url) = result {
                    Task { await presets.importLegacyIni(at: url) }
                }
            }
        )
    }

    /// Legacy desktop config INIs (prepare config import): no dedicated
    /// system UTType exists — map the .ini extension; the plain-text
    /// fallback keeps the picker usable.
    private static let iniTypes: [UTType] =
        [UTType(filenameExtension: "ini", conformingTo: .data) ?? .plainText]

    // MARK: Sidebar blocks

    private var sidebarHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !typesInSidebar {
                printerBlock
                filamentBlock
            }
            processBlock
        }
    }

    private func blockTitle(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    /// A combo-box face: the current value with a chevron, on a field.
    private func comboLabel(_ name: String) -> some View {
        HStack(spacing: 6) {
            Text(name.isEmpty ? "Not selected" : name)
                .font(.callout)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .background(DesktopTheme.cardBackground, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(RoundedRectangle(cornerRadius: 7))
    }

    private func iconButton(
        _ symbol: String, label: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body)
                .frame(width: 40, height: 40)
                .background(DesktopTheme.cardBackground, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// The categorized preset list a combo opens (a popover beside the
    /// combo on iPad, a sheet on iPhone).
    private func presetChooser(
        entries: [PresetEntry], selected: String, onSelect: @escaping (String) -> Void
    ) -> some View {
        List {
            InlinePresetList(
                entries: entries,
                selected: selected,
                filterCompatible: filterCompatible,
                globalFilter: filterCompatible,
                onSelect: onSelect
            )
        }
        .frame(minWidth: 340, idealWidth: 380, minHeight: 420, idealHeight: 560)
    }

    private func presetCombo(_ kind: PresetKind) -> some View {
        Button {
            comboKind = kind
        } label: {
            comboLabel(currentPreset(for: kind))
        }
        .buttonStyle(.plain)
        .disabled(presets.isSelecting)
        .accessibilityIdentifier("combo.\(kind)")
        .popover(isPresented: Binding(
            get: { comboKind == kind },
            set: { if !$0 { comboKind = nil } }
        )) {
            presetChooser(
                entries: presetList(for: kind),
                selected: currentPreset(for: kind)
            ) { name in
                comboKind = nil
                selectAfterChooserCloses(kind, name)
            }
        }
    }

    /// A preset picked in a chooser: the unsaved-changes question (if any)
    /// can only be presented once the chooser has finished closing.
    private func selectAfterChooserCloses(_ kind: PresetKind, _ name: String) {
        Task {
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return  // cancelled with the view: nothing to select
            }
            requestSelect(kind, name)
        }
    }

    // MARK: Printer

    private var printerBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                blockTitle("Printer")
                Spacer()
                moreMenu
            }
            HStack(spacing: 6) {
                presetCombo(.machine)
                iconButton("square.and.pencil", label: "Edit printer settings") {
                    editorPage = nil
                    editingKind = .machine
                }
            }
            if !presets.hasListedMachine {
                // Fresh install sits on the "- default -" printer; slicing
                // is refused (SliceService) until a real machine is selected
                // — show why, instead of a dead button.
                Label("Select a printer to enable slicing", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.yellow)
            }
            printerQuickRows
        }
    }

    /// Nozzle and plate type, the two printer choices the desktop sidebar
    /// keeps one tap away.
    @ViewBuilder
    private var printerQuickRows: some View {
        if let family = nozzleFamily {
            HStack {
                Text("Nozzle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Picker("Nozzle", selection: Binding(
                        get: { presets.selection.machine },
                        set: { requestSelect(.machine, $0) }
                    )) {
                        ForEach(family.variants) { variant in
                            Text("\(variant.label) mm").tag(variant.presetName)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text("\(family.currentLabel) mm")
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .font(.callout)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
                }
                .disabled(presets.isSelecting)
            }
        }
        // Desktop shows the plate only where the printer has a choice.
        if let bedType = presets.bedType, bedType.selectable {
            HStack {
                Text("Plate type")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                PlateTypeRow(state: bedType) { value in
                    Task { await presets.setBedType(value) }
                }
                .labelsHidden()
                .disabled(presets.isSelecting)
            }
        }
    }

    /// Everything the old pill carried besides presets and pages: setup,
    /// preferences, filters, config import/export, model libraries.
    private var moreMenu: some View {
        Menu {
            Button {
                setupPresented = true
            } label: {
                Label("Setup wizard\u{2026}", systemImage: "wand.and.stars")
            }
            Button {
                preferencesPresented = true
            } label: {
                Label("Preferences\u{2026}", systemImage: "gearshape")
            }
            Divider()
            Toggle(isOn: $filterCompatible) {
                Label("Hide incompatible presets", systemImage: "line.3.horizontal.decrease.circle")
            }
            Toggle(isOn: $autoSlice) {
                Label("Slice automatically", systemImage: "arrow.triangle.2.circlepath")
            }
            Divider()
            Menu {
                Button {
                    importPresetPresented = true
                } label: {
                    Label("Import preset\u{2026}", systemImage: "square.and.arrow.down")
                }
                Button {
                    importBundlePresented = true
                } label: {
                    Label("Import config bundle\u{2026}", systemImage: "shippingbox")
                }
                Button {
                    importIniPresented = true
                } label: {
                    Label("Import INI\u{2026}", systemImage: "arrow.down.doc")
                }
                Divider()
                // Desktop DiffPresetDialog parity: compare two presets of
                // one kind side by side.
                compareButton(.machine, "Compare printer presets\u{2026}")
                compareButton(.filament, "Compare filament presets\u{2026}")
                compareButton(.process, "Compare process presets\u{2026}")
                Divider()
                Button {
                    Task { await presets.exportCurrentConfigs() }
                } label: {
                    Label("Export current presets\u{2026}", systemImage: "square.and.arrow.up")
                }
                if let exported = presets.lastExportDirectory {
                    ShareLink(item: exported) {
                        Label("Share \(exported.lastPathComponent)", systemImage: "square.and.arrow.up.circle")
                    }
                }
            } label: {
                Label("Presets and configs", systemImage: "arrow.left.arrow.right.square")
            }
            // Desktop File ▸ model-library links (files.model-links).
            Menu {
                Text("Safari downloads land in Files ▸ OrcaPad ▸ Downloads when saved there.")
                Button {
                    openURL(URL(string: "https://www.printables.com")!)
                } label: {
                    Label("Printables", systemImage: "square.grid.2x2")
                }
                Button {
                    openURL(URL(string: "https://www.makerworld.com")!)
                } label: {
                    Label("MakerWorld", systemImage: "globe")
                }
                Button {
                    openURL(URL(string: "https://www.thingiverse.com")!)
                } label: {
                    Label("Thingiverse", systemImage: "triangle")
                }
            } label: {
                Label("Model libraries", systemImage: "arrow.down.app")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body)
                .frame(width: 40, height: 30)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More")
    }

    private func compareButton(_ kind: PresetKind, _ title: String) -> some View {
        Button {
            compareKind = kind
            comparePresented = true
        } label: {
            Label(title, systemImage: "square.split.2x1")
        }
    }

    // MARK: Filament

    private var filamentBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 2) {
                blockTitle("Filament")
                Spacer()
                if presets.filamentSlots.count > 1 {
                    // Desktop "Flushing volumes" (purge between filaments).
                    Button {
                        flushPresented = true
                    } label: {
                        Image(systemName: "drop.halffull")
                            .frame(width: 40, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Flushing volumes")
                }
                Button {
                    Task { await presets.removeFilament(slot: presets.filamentSlots.count - 1) }
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 40, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(presets.filamentSlots.count <= 1 || presets.isSelecting)
                .accessibilityLabel("Remove last filament")
                Button {
                    Task { await presets.addFilament() }
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 40, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(presets.isSelecting)
                .accessibilityLabel("Add filament")
            }
            if presets.filamentSlots.isEmpty {
                HStack(spacing: 6) {
                    presetCombo(.filament)
                    filamentEditButton
                }
            } else {
                ForEach(Array(presets.filamentSlots.enumerated()), id: \.offset) { index, slot in
                    HStack(spacing: 6) {
                        filamentSlotBadge(index: index, colour: slot.colour)
                        // The first slot is the filament the settings edit.
                        if index == 0, slot.presetName == presets.selection.filament {
                            presetCombo(.filament)
                        } else {
                            filamentSlotCombo(index: index, slot: slot)
                        }
                        if index == 0 { filamentEditButton }
                    }
                }
            }
        }
    }

    private var filamentEditButton: some View {
        iconButton("square.and.pencil", label: "Edit filament settings") {
            editorPage = nil
            editingKind = .filament
        }
    }

    /// The slot's number on its colour; tap to change the colour.
    private func filamentSlotBadge(index: Int, colour: String) -> some View {
        Button {
            colourSlot = index
        } label: {
            Text("\(index + 1)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.7), radius: 1)
                .frame(width: 30, height: 40)
                .background(Color(hex: colour) ?? .gray, in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(DesktopTheme.outline, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(presets.isSelecting)
        .accessibilityLabel("Filament \(index + 1) colour")
    }

    private func filamentSlotCombo(index: Int, slot: EnginePresets.FilamentSlot) -> some View {
        Button {
            comboSlot = index
        } label: {
            comboLabel(slot.presetName)
        }
        .buttonStyle(.plain)
        .disabled(presets.isSelecting)
        .popover(isPresented: Binding(
            get: { comboSlot == index },
            set: { if !$0 { comboSlot = nil } }
        )) {
            presetChooser(
                entries: presetList(for: .filament),
                selected: slot.presetName
            ) { name in
                comboSlot = nil
                if index == 0 {
                    selectAfterChooserCloses(.filament, name)
                } else {
                    Task { await presets.selectFilamentPreset(slot: index, name: name) }
                }
            }
        }
    }

    // MARK: Process

    private var processBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                blockTitle("Process")
                // Desktop's Global / Objects switch.
                scopeSwitch
                Spacer()
                if processScope == .global {
                    modeMenu(for: .process)
                    PresetActionsMenu(kind: .process)
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 32, minHeight: 30)
                }
            }
            if processScope == .global {
                if !typesInSidebar { presetCombo(.process) }
                pageTabs(.process, selection: $activePage)
                searchField
            }
        }
    }

    /// Not a segmented Picker: when the sidebar makes room for the keyboard,
    /// iOS 27 can leave that control's glass lens animating for good.
    private var scopeSwitch: some View {
        HStack(spacing: 0) {
            ForEach(ProcessScope.allCases, id: \.self) { scope in
                let isOn = scope == processScope
                Button {
                    processScope = scope
                } label: {
                    Text(scope.rawValue)
                        .font(.footnote.weight(isOn ? .semibold : .regular))
                        .foregroundStyle(isOn ? Color.white : DesktopTheme.quietText)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 28)
                        .background(isOn ? DesktopTheme.accent : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(2)
        .background(DesktopTheme.cardBackground, in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("process.scope")
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search settings", text: $search)
                .commitsOnBlur {} // for the keyboard's room: it filters as you type
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !search.isEmpty {
                Button {
                    search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(minHeight: 36)
        .background(DesktopTheme.cardBackground, in: RoundedRectangle(cornerRadius: 7))
    }

    /// Simple / Advanced / Expert for one kind (desktop: the Advanced
    /// switch in the Process header).
    private func modeMenu(for kind: PresetKind) -> some View {
        Menu {
            Picker("Settings level", selection: Binding(
                get: { mode(for: kind) },
                set: { setMode($0, for: kind) }
            )) {
                ForEach(SettingsModeFilter.allCases) { level in
                    Text(level.rawValue).tag(level)
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(mode(for: kind).rawValue)
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
            .font(.caption.weight(.medium))
            .fixedSize()
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Settings level: \(mode(for: kind).rawValue)")
    }

    // MARK: Printer / filament settings sheet

    /// Desktop edit-preset dialog: the printer's or the filament's preset
    /// list, actions and settings pages, away from the sidebar.
    @ViewBuilder
    private var presetEditorSheet: some View {
        if let kind = editingKind {
            NavigationStack {
                VStack(spacing: 0) {
                    pageTabs(kind, selection: $editorPage)
                        .padding(.horizontal, 12)
                    List {
                        presetPickerSection(kind)
                        if kind == .machine {
                            printerInfoSection
                        } else {
                            filamentActionsSection
                        }
                        settingsSections(kind, page: $editorPage)
                    }
                }
                .navigationTitle(kind == .machine ? "Printer settings" : "Filament settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        modeMenu(for: kind)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { editingKind = nil }
                    }
                }
                .sheet(isPresented: $bedShapePresented) {
                    BedShapeSheet(presets: presets)
                }
                .confirmationDialog(
                    "Unsaved changes",
                    isPresented: unsavedChangesPresented(inEditor: true),
                    titleVisibility: .visible,
                    presenting: pendingSelection
                ) { pending in
                    unsavedChangesActions(pending)
                } message: { pending in
                    unsavedChangesMessage(pending)
                }
            }
        }
    }

    // MARK: Unsaved-changes question (shared by the sidebar and the sheet)

    /// Only the presenter on top may show the question: the sidebar while
    /// the settings sheet is closed, the sheet while it is open.
    private func unsavedChangesPresented(inEditor: Bool) -> Binding<Bool> {
        Binding(
            get: { pendingSelection != nil && (editingKind != nil) == inEditor },
            set: { if !$0 { pendingSelection = nil } }
        )
    }

    @ViewBuilder
    private func unsavedChangesActions(_ pending: PendingSelection) -> some View {
        Button("Discard \(pending.modified) change(s) and switch", role: .destructive) {
            Task { await presets.select(kind: pending.kind, name: pending.name) }
        }
        Button("Transfer \(pending.modified) change(s)") {
            Task {
                await presets.selectTransferringModifications(
                    kind: pending.kind, name: pending.name)
            }
        }
        Button("Keep editing", role: .cancel) {}
    }

    private func unsavedChangesMessage(_ pending: PendingSelection) -> some View {
        Text("The current preset has \(pending.modified) modified setting(s). Save them as a user preset from the preset menu first, discard them, or transfer them onto the new preset.")
    }

    private func setMode(_ filter: SettingsModeFilter, for kind: PresetKind) {
        switch kind {
        case .machine: machineMode = filter.rawValue
        case .filament: filamentMode = filter.rawValue
        case .process: processMode = filter.rawValue
        }
        if kind == .process { activePage = nil } else { editorPage = nil }
    }

    /// Cross-kind search jump (board cycle-0.15): reveal the owning kind +
    /// page. When the matched option would be hidden at that kind's current
    /// mode level, the level is elevated to Expert (desktop search unhides
    /// options too) so the destination row is actually visible.
    private func jumpToSetting(kind: PresetKind, key: String, page: String) {
        let filter = mode(for: kind)
        if case .success(let index) = ConfigSchema.index,
           let option = index[key],
           !ConfigSchema.isVisible(mode: option.mode ?? 0, filter: filter) {
            setMode(.expert, for: kind)
        }
        if kind == .process {
            activePage = page
        } else {
            // Printer and filament settings live in their own sheet.
            editorPage = page
            editingKind = kind
        }
        search = ""
    }

    private func presetList(for kind: PresetKind) -> [PresetEntry] {
        // Setup-wizard visibility (desktop installed sets); the chooser
        // itself hides or reveals incompatible entries.
        presets.visibleEntries(for: kind)
    }

    private func currentPreset(for kind: PresetKind) -> String {
        switch kind {
        case .machine:
            return presets.selection.machine
        case .filament:
            return presets.selection.filament
        case .process:
            return presets.selection.process
        }
    }

    @ViewBuilder
    private func presetMenuButton(kind: PresetKind, entry: PresetEntry, selected: Bool) -> some View {
        Button {
            requestSelect(kind, entry.name)
        } label: {
            if selected {
                Label(entry.name, systemImage: "checkmark")
            } else {
                Text(entry.name)
            }
        }
    }

    /// One kind's settings pages as a row of desktop tabs (process:
    /// Quality / Strength / Speed / Support …), the selected one underlined.
    @ViewBuilder
    private func pageTabs(_ kind: PresetKind, selection: Binding<String?>) -> some View {
        switch SettingsPageModel.build(
            kind: kind,
            edited: presets.editedConfigs[kind] ?? [:],
            modified: presets.modifiedKeys(in: kind),
            filter: mode(for: kind),
            search: ""
        ) {
        case .success(let pages):
            let current = selection.wrappedValue ?? pages.first?.title
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(pages) { page in
                        let selected = current == page.title
                        Button {
                            selection.wrappedValue = page.title
                        } label: {
                            Text(page.title)
                                .font(.footnote.weight(selected ? .semibold : .regular))
                                .lineLimit(1)
                                .foregroundStyle(
                                    selected ? DesktopTheme.accentText : DesktopTheme.quietText
                                )
                                .padding(.horizontal, 8)
                                .frame(height: 38)
                                .overlay(alignment: .bottom) {
                                    Rectangle()
                                        .fill(selected ? DesktopTheme.accent : Color.clear)
                                        .frame(height: 2)
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .withoutScrollEdgeEffect()
            .overlay(alignment: .bottom) {
                Rectangle().fill(DesktopTheme.separator).frame(height: 1)
            }
        case .failure:
            EmptyView()
        }
    }

    /// The scrolling part of the sidebar: the process settings of the
    /// selected page (or cross-kind search results). `includeHeader` puts
    /// the Printer / Filament / Process blocks at the top of the same
    /// scroll (compact width).
    private func settingsList(includeHeader: Bool) -> some View {
        List {
            settingsListRows(includeHeader: includeHeader)
                // Rows sit on the panel colour (a plain list would paint
                // them with the system background).
                .listRowBackground(DesktopTheme.panelBackground)
        }
        // Flat desktop rows on the panel colour, not grouped cards.
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 0, for: .scrollContent)
        // Desktop density: rows as tall as their field, no gaps between
        // the groups beyond their titles.
        .environment(\.defaultMinListRowHeight, 40)
        .listSectionSpacing(0)
        .withoutScrollEdgeEffect()
        .background(DesktopTheme.panelBackground)
    }

    @ViewBuilder
    private func settingsListRows(includeHeader: Bool) -> some View {
            if includeHeader {
                Section {
                    sidebarHeader
                        .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 6, trailing: 12))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            if trimmedSearch.isEmpty {
                let modified = presets.modifiedKeys(in: .process).count
                if modified > 0 {
                    Section {
                        Button("Reset \(modified) modified process settings") {
                            Task { await presets.resetKind(.process) }
                        }
                        .font(.caption)
                    }
                }
                settingsSections(.process, page: $activePage)

                Section {
                    NavigationLink {
                        ResolvedConfigView(presets: presets)
                    } label: {
                        Label("Resolved configuration", systemImage: "doc.text.magnifyingglass")
                    }
                } footer: {
                    sliceFooter
                }
            } else {
                // Cross-kind search: while the query is non-empty, grouped
                // results across ALL THREE kinds replace the page; tapping
                // one jumps to its kind and page.
                SettingsSearchResults(
                    presets: presets,
                    query: trimmedSearch,
                    onJump: jumpToSetting
                )
            }
    }

    private var trimmedSearch: String {
        search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Current selection + inline EXPANDABLE categorized preset list.
    @ViewBuilder
    private func presetPickerSection(_ kind: PresetKind) -> some View {
        Section {
            presetHeader(kind)
            if expandedKind == kind {
                InlinePresetList(
                    entries: presetList(for: kind),
                    selected: currentPreset(for: kind),
                    filterCompatible: filterCompatible,
                    globalFilter: filterCompatible
                ) { name in
                    requestSelect(kind, name)
                    expandedKind = nil
                }
            }
        }
    }

    private func presetHeader(_ kind: PresetKind) -> some View {
        let symbol: String
        switch kind {
        case .machine: symbol = "printer"
        case .filament: symbol = "circle.dotted.circle"
        case .process: symbol = "slider.horizontal.3"
        }
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                expandedKind = expandedKind == kind ? nil : kind
            }
        } label: {
            HStack {
                Label(currentPreset(for: kind), systemImage: symbol)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Spacer()
                Image(systemName: expandedKind == kind ? "chevron.up" : "chevron.down")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Printer-only info rows: plate type + print volume.
    private var printerInfoSection: some View {
        Section("Printer") {
            // Board cycle-0.15: sibling nozzle presets of the same printer
            // family ("<family> <diameter> nozzle" vendor naming).
            if let family = nozzleFamily {
                nozzleRow(family)
            }
            if let bedType = presets.bedType {
                PlateTypeRow(state: bedType) { value in
                    Task { await presets.setBedType(value) }
                }
                .disabled(presets.isSelecting)
            }
            if let volume = presets.printVolume {
                LabeledContent("Print volume") {
                    Text(String(format: "%.0f × %.0f mm", volume.width, volume.depth))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Button {
                bedShapePresented = true
            } label: {
                Label("Bed shape\u{2026}", systemImage: "rectangle.dashed")
            }
            HStack {
                Text("Printer preset")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                PresetActionsMenu(kind: .machine)
                    .font(.caption)
            }
        }
    }

    /// Filament page actions (prepare create-wizards entry): the same
    /// preset menu the process page has — save/delete/reset plus the
    /// create-filament wizard.
    private var filamentActionsSection: some View {
        Section("Filament") {
            HStack {
                Text("Filament preset")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                PresetActionsMenu(kind: .filament)
                    .font(.caption)
            }
            let modified = presets.modifiedKeys(in: .filament).count
            if modified > 0 {
                Button("Reset \(modified) modified filament settings") {
                    Task { await presets.resetKind(.filament) }
                }
                .font(.caption)
            }
        }
    }

    // MARK: Nozzle selector (board cycle-0.15)

    /// One nozzle diameter offered by the current printer family.
    private struct NozzleVariant: Identifiable {
        let diameter: Double
        let label: String
        let presetName: String
        var id: String { presetName }
    }

    /// The sibling machine presets sharing one printer family name (the
    /// text before the "<diameter> nozzle" suffix).
    private struct NozzleFamily {
        let variants: [NozzleVariant]  // ascending diameter
        let currentLabel: String
    }

    /// Parses "<family> <diameter> nozzle" (desktop vendor convention,
    /// e.g. "Afinia H+1(HS) 0.4 nozzle", occasionally trailing spaces).
    /// Names without that exact suffix ("… 0.4 nozzle PoopTool") have no
    /// nozzle family and return nil.
    private static func parseNozzle(name: String) -> (family: String, label: String, diameter: Double)? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasSuffix("nozzle") else { return nil }
        let body = String(trimmed.dropLast("nozzle".count))
            .trimmingCharacters(in: .whitespaces)
        guard let separator = body.lastIndex(of: " ") else { return nil }
        let label = String(body[body.index(after: separator)...])
            .trimmingCharacters(in: .whitespaces)
        let family = String(body[..<separator]).trimmingCharacters(in: .whitespaces)
        guard let diameter = Double(label.replacingOccurrences(of: ",", with: ".")),
              !family.isEmpty else { return nil }
        return (family, label, diameter)
    }

    /// The current machine's nozzle sibling set — shown only when the
    /// family actually offers more than the selected diameter (each sibling
    /// is a full machine preset; switching goes through the normal preset
    /// select path, unsaved-changes guard included).
    private var nozzleFamily: NozzleFamily? {
        let current = presets.selection.machine
        guard let parsed = Self.parseNozzle(name: current) else { return nil }
        let variants = presetList(for: .machine)
            .compactMap { entry -> NozzleVariant? in
                guard let match = Self.parseNozzle(name: entry.name),
                      match.family == parsed.family
                else { return nil }
                return NozzleVariant(
                    diameter: match.diameter,
                    label: match.label,
                    presetName: entry.name
                )
            }
            .sorted { $0.diameter < $1.diameter }
        guard variants.contains(where: { $0.diameter != parsed.diameter }) else { return nil }
        return NozzleFamily(variants: variants, currentLabel: parsed.label)
    }

    private func nozzleRow(_ family: NozzleFamily) -> some View {
        Menu {
            Picker("Nozzle", selection: Binding(
                get: { presets.selection.machine },
                set: { requestSelect(.machine, $0) }
            )) {
                ForEach(family.variants) { variant in
                    Text("\(variant.label) mm").tag(variant.presetName)
                }
            }
        } label: {
            LabeledContent {
                HStack(spacing: 4) {
                    Text("\(family.currentLabel) mm")
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            } label: {
                Label("Nozzle", systemImage: "circle.circle")
            }
        }
        .disabled(presets.isSelecting)
    }

    private func settingsSections(_ kind: PresetKind, page: Binding<String?>) -> some View {
        SettingsPagesSections(
            kind: kind,
            filter: mode(for: kind),
            // Search routes through the cross-kind results list; the page
            // itself always renders unfiltered here.
            search: "",
            externalSelectedPage: page
        )
    }

    /// Selecting another preset discards the edited copy (engine
    /// select_preset), so modified presets ask first — desktop parity.
    private func requestSelect(_ kind: PresetKind, _ name: String) {
        let modified = presets.modifiedKeys(in: kind).count
        let current: String
        switch kind {
        case .machine: current = presets.selection.machine
        case .filament: current = presets.selection.filament
        case .process: current = presets.selection.process
        }
        if modified > 0 && name != current {
            pendingSelection = PendingSelection(kind: kind, name: name, modified: modified)
        } else {
            Task { await presets.select(kind: kind, name: name) }
        }
    }

    private func presetLabel(_ name: String, symbol: String) -> some View {
        Label(name.isEmpty ? "Not selected" : name, systemImage: symbol)
            .lineLimit(1)
    }

    private func settingsLabel(_ title: String, kind: PresetKind) -> some View {
        let modified = presets.modifiedKeys(in: kind).count
        return HStack {
            Label(title, systemImage: "gearshape")
            Spacer()
            if modified > 0 {
                Text("\(modified) modified")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
            }
        }
    }

    @ViewBuilder
    private var sliceFooter: some View {
        if let failure = environment.slicing.lastFailure {
            Text("Last slice failed: \(failure.localizedDescription)")
                .foregroundStyle(.red)
        } else if let outcome = environment.slicing.lastOutcome {
            HStack {
                Text(
                    "G-code ready — \(outcome.outputURL.lastPathComponent) · ~" +
                        "\(Int(outcome.result.timeEstimateSeconds / 60)) min"
                )
                Spacer()
                ShareLink(item: outcome.outputURL) {
                    Label("Export G-code", systemImage: "square.and.arrow.up")
                }
                .font(.caption.weight(.semibold))
            }
            SliceWarningsList(warnings: outcome.result.warnings)
        }
    }
}

/// Desktop sidebar "Plate type" (project `curr_bed_type`): bed temperatures
/// are chosen by it. Machines without selectable plates show the engine's
/// fixed default read-only. Labels come from the engine schema.
private struct PlateTypeRow: View {
    let state: BedTypeState
    let onSelect: (Int32) -> Void

    var body: some View {
        switch ConfigSchema.index {
        case .failure(let failure):
            Label(failure.localizedDescription, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
        case .success(let index):
            let labels = index["curr_bed_type"]?.enumLabels ?? []
            if labels.count != Int(state.count) - 1 {
                Label(
                    "Plate type: schema has \(labels.count) labels, engine has \(state.count - 1) types",
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.red)
            } else if state.selectable {
                Picker(selection: Binding(
                    get: { state.current },
                    set: { onSelect($0) }
                )) {
                    ForEach(state.supported, id: \.self) { value in
                        Text(label(value, labels)).tag(value)
                    }
                } label: {
                    Label("Plate type", systemImage: "square.grid.3x3.square")
                }
            } else {
                LabeledContent {
                    Text(label(state.current, labels)).foregroundStyle(.secondary)
                } label: {
                    Label("Plate type", systemImage: "square.grid.3x3.square")
                }
            }
        }
    }

    /// Engine BedType v (1-based) ↔ schema enum index v-1 (count verified).
    private func label(_ value: Int32, _ labels: [String]) -> String {
        labels[Int(value) - 1]
    }
}

/// Desktop slicing notifications parity: engine warnings after a slice, with
/// the desktop's texts for coded G-code warnings (Plater.cpp
/// get_slice_warning_string, GLCanvas3D.cpp conflict text).
struct SliceWarningsList: View {
    let warnings: [SliceWarning]

    init(warnings: [SliceWarning]) {
        // Desktop shows no text for "not_generate_timelapse" (Plater.cpp).
        self.warnings = warnings.filter { $0.code != "not_generate_timelapse" }
    }

    var body: some View {
        if !warnings.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: warning.level == .critical
                              ? "exclamationmark.octagon.fill"
                              : warning.level == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                            .foregroundStyle(warning.level == .critical ? Color.red
                                             : warning.level == .warning ? Color.orange : Color.secondary)
                        Text(Self.text(for: warning))
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.top, 6)
        }
    }

    static func text(for warning: SliceWarning) -> String {
        let params = warning.detail.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        switch warning.code {
        case "bed_temperature_too_high_than_filament":
            return "The current hot bed temperature is relatively high. The nozzle may be clogged when printing this filament in a closed enclosure. Please open the front door and/or remove the upper glass."
        case "the_actual_nozzle_hrc_smaller_than_the_required_nozzle_hrc":
            return "The nozzle hardness required by the filament is higher than the default nozzle hardness of the printer. Please replace the hardened nozzle or filament, otherwise, the nozzle will be attrited or damaged."
        case "not_support_traditional_timelapse":
            return "Enabling traditional timelapse photography may cause surface imperfections. It is recommended to change to smooth mode."
        case "smooth_timelapse_without_prime_tower":
            return "Smooth mode for timelapse is enabled, but the prime tower is off, which may cause print defects. Please enable the prime tower, re-slice and print again."
        case "gcode_path_conflict" where params.count == 4:
            let z = Double(params[2]).map { String(format: "%.2f", $0) } ?? params[2]
            return "Conflicts of G-code paths have been found at layer \(params[3]), Z = \(z)mm. Please separate the conflicted objects farther (\(params[0]) <-> \(params[1]))."
        default:
            let base = warning.message.isEmpty ? warning.code : warning.message
            return warning.source == .objectStep && !warning.detail.isEmpty
                ? "\(warning.detail): \(base)" : base
        }
    }
}


/// Inline categorized preset list (the pill's kind pages embed it instead
/// of pushing a picker screen). Vendor sections, checkmark on the current
/// selection, warning glyph on incompatible entries.
private struct HeaderInsets: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }
}

private struct InlinePresetList: View {
    let entries: [PresetEntry]
    let selected: String
    /// Desktop preset combos: incompatible entries hidden unless asked.
    var filterCompatible = true
    /// Global preference passed down (desktop: filter presets everywhere).
    var globalFilter = true
    let onSelect: (String) -> Void

    @State private var search = ""
    @State private var showIncompatible = false

    private var visible: [PresetEntry] {
        let filtering = globalFilter ? !showIncompatible : false
        var list = filtering && entries.contains(where: { !$0.isCompatible })
            ? entries.filter(\.isCompatible)
            : entries
        if !search.isEmpty {
            list = list.filter {
                $0.name.localizedCaseInsensitiveContains(search) ||
                    $0.vendor.localizedCaseInsensitiveContains(search)
            }
        }
        return list
    }

    private var groups: [(vendor: String, entries: [PresetEntry])] {
        let visibleList = visible
        let others = visibleList.filter { $0.origin != .system }
        let byVendor = Dictionary(grouping: visibleList.filter { $0.origin == .system }) {
            $0.vendor.isEmpty ? "Other" : $0.vendor
        }
        var result: [(String, [PresetEntry])] = []
        if !others.isEmpty { result.append(("Project / user", others)) }
        result.append(contentsOf: byVendor.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 })
        return result
    }

    var body: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search presets", text: $search)
                    .accessibilityIdentifier("presets.search")
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            .font(.callout)
            if entries.contains(where: { !$0.isCompatible }) {
                Toggle("Show incompatible presets", isOn: $showIncompatible)
                    .font(.caption)
            }
        }
        ForEach(groups, id: \.vendor) { group in
            Section(group.vendor) {
                ForEach(group.entries, id: \.name) { entry in
                    Button {
                        onSelect(entry.name)
                    } label: {
                        HStack {
                            if entry.name == selected {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                            Text(entry.name)
                                .foregroundStyle(entry.isCompatible ? Color.primary : Color.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                            if !entry.isCompatible {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                            Spacer()
                        }
                    }
                }
            }
        }
    }
}

/// Desktop ConfigWizard parity (user spec): pick printers, then CHECK the
/// filaments that belong in the filament list. The checked sets persist and
/// every preset list shows only installed system presets (user/project
/// presets always show). Picking a printer pre-checks its compatible
/// filaments (desktop: default materials).
struct SetupWizardSheet: View {
    let presets: PresetStore

    enum Step: String, CaseIterable, Identifiable {
        case printers = "Printers"
        case filaments = "Filaments"

        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var step: Step = .printers
    @State private var selectedPrinters: Set<String> = []
    @State private var selectedFilaments: Set<String> = []
    @State private var search = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Step", selection: $step) {
                    ForEach(Step.allCases) { candidate in
                        Text(candidate.rawValue).tag(candidate)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                List {
                    switch step {
                    case .printers: printerGroups
                    case .filaments: filamentGroups
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        presets.setInstalled(
                            printers: selectedPrinters,
                            filaments: selectedFilaments
                        )
                        dismiss()
                    }
                }
            }
        }
        .onAppear {
            selectedPrinters = presets.installedPrinters
            selectedFilaments = presets.installedFilaments
        }
    }

    // MARK: Printers (vendor-grouped checklists)

    @ViewBuilder
    private var printerGroups: some View {
        ForEach(group(entries: presets.machines), id: \.0) { group in
            Section(group.0) {
                ForEach(group.1, id: \.name) { entry in
                    checkRow(
                        name: entry.name,
                        checked: selectedPrinters.contains(entry.name),
                        hint: !entry.isCompatible ? "incompatible with current filaments" : nil
                    ) {
                        if selectedPrinters.contains(entry.name) {
                            selectedPrinters.remove(entry.name)
                        } else {
                            selectedPrinters.insert(entry.name)
                            preselectCompatibleFilaments(with: entry)
                        }
                    }
                }
            }
        }
    }

    /// Desktop: picking a printer installs its default materials — we
    /// pre-check every filament compatible with it.
    private func preselectCompatibleFilaments(with printer: PresetEntry) {
        for entry in presets.filaments where entry.isCompatible {
            if entry.vendor == printer.vendor || entry.origin != .system {
                selectedFilaments.insert(entry.name)
            }
        }
    }

    // MARK: Filaments (vendor-grouped checklists)

    @ViewBuilder
    private var filamentGroups: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search filaments", text: $search)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
        }
        ForEach(group(entries: filteredFilaments), id: \.0) { group in
            Section(group.0) {
                ForEach(group.1, id: \.name) { entry in
                    checkRow(
                        name: entry.name,
                        checked: selectedFilaments.contains(entry.name),
                        hint: !entry.isCompatible ? "not compatible with the selected printers" : nil
                    ) {
                        if selectedFilaments.contains(entry.name) {
                            selectedFilaments.remove(entry.name)
                        } else {
                            selectedFilaments.insert(entry.name)
                        }
                    }
                }
            }
        }
    }

    private var filteredFilaments: [PresetEntry] {
        guard !search.isEmpty else { return presets.filaments }
        return presets.filaments.filter {
            $0.name.localizedCaseInsensitiveContains(search) ||
                $0.vendor.localizedCaseInsensitiveContains(search)
        }
    }

    // MARK: helpers

    private func group(entries: [PresetEntry]) -> [(String, [PresetEntry])] {
        let others = entries.filter { $0.origin != .system }
        let byVendor = Dictionary(grouping: entries.filter { $0.origin == .system }) {
            $0.vendor.isEmpty ? "Other" : $0.vendor
        }
        var result: [(String, [PresetEntry])] = []
        if !others.isEmpty { result.append(("Project / user", others)) }
        result.append(contentsOf: byVendor.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 })
        return result
    }

    private func checkRow(
        name: String, checked: Bool, hint: String?, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if let hint {
                        Text(hint)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
            }
        }
    }
}
