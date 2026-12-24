// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import Observation
import OrcaBridge

struct PresetSelection: Equatable, Sendable {
    var machine: String
    var filament: String
    var process: String

    static let empty = PresetSelection(
        machine: "",
        filament: "",
        process: ""
    )

    var isComplete: Bool {
        !machine.isEmpty && !filament.isEmpty && !process.isEmpty
    }
}

private struct PresetLoadPayload: Sendable {
    let engine: EnginePresets
    let machines: [PresetEntry]
    let filaments: [PresetEntry]
    let processes: [PresetEntry]
    let selection: PresetSelection
    let printVolume: PrintVolume
    let bedType: BedTypeState
    let editedConfigs: [PresetKind: [String: String]]
    let systemConfigs: [PresetKind: [String: String]]
    let filamentSlots: [EnginePresets.FilamentSlot]
    let warning: AppFailure?
    /// Non-failure, UI-visible note from the load (e.g. a stored selection
    /// that is no longer listed was replaced by the engine defaults).
    let notice: String?

    init(engine: EnginePresets, machines: [PresetEntry], filaments: [PresetEntry],
         processes: [PresetEntry], selection: PresetSelection,
         printVolume: PrintVolume, bedType: BedTypeState,
         editedConfigs: [PresetKind: [String: String]],
         systemConfigs: [PresetKind: [String: String]],
         filamentSlots: [EnginePresets.FilamentSlot],
         warning: AppFailure?, notice: String? = nil) {
        self.engine = engine
        self.machines = machines
        self.filaments = filaments
        self.processes = processes
        self.selection = selection
        self.printVolume = printVolume
        self.bedType = bedType
        self.editedConfigs = editedConfigs
        self.systemConfigs = systemConfigs
        self.filamentSlots = filamentSlots
        self.warning = warning
        self.notice = notice
    }
}

/// Desktop `app_config` per-printer `curr_bed_type` memory: the engine resets
/// the plate type to the machine default on machine change, then the user's
/// last choice for that machine is re-applied when still valid.
private enum BedTypeMemory {
    static let key = "preset.bedTypes"

    static func load() -> [String: Int32] {
        let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        return raw.mapValues(Int32.init)
    }

    static func store(_ memory: [String: Int32]) {
        UserDefaults.standard.set(memory.mapValues(Int.init), forKey: key)
    }

    /// Re-applies the remembered choice. Returns the resulting engine state
    /// and whether the remembered value was stale (no longer offered).
    static func apply(
        _ remembered: Int32?,
        engine: EnginePresets
    ) throws -> (BedTypeState, stale: Bool) {
        let state = try engine.bedType().get()
        guard let remembered, remembered != state.current else { return (state, false) }
        guard state.selectable, state.supported.contains(remembered) else {
            return (state, true)
        }
        try engine.setBedType(remembered).get()
        return (try engine.bedType().get(), false)
    }
}

@MainActor
@Observable
final class PresetStore {
    enum Phase: Sendable {
        case idle
        case loading
        case ready
        case failed(AppFailure)
    }

    private enum DefaultsKey {
        static let machine = "preset.machine"
        static let filament = "preset.filament"
        static let process = "preset.process"
    }

    private let status: StatusCenter
    private var engine: EnginePresets?
    /// Wired by AppEnvironment: preset operations must REJECT while the
    /// engine is slicing — without this they silently park on the engine
    /// mutex for the whole slice and apply minutes later, which reads as
    /// dead controls (the document commands already reject while busy).
    var engineIsSlicing: (() -> Bool)?

    var isEngineBusy: Bool { engineIsSlicing?() ?? false }

    /// A real (listed) machine preset is selected. A fresh install sits on
    /// the engine's "- default -" printer, which is NOT listed and slices
    /// with raw engine defaults the Bridge itself calls unsafe — UI gates
    /// Slice on this (desktop solves first-run with the ConfigWizard).
    var hasListedMachine: Bool {
        machines.contains { $0.name == selection.machine }
    }
    private(set) var phase: Phase = .idle
    private(set) var machines: [PresetEntry] = []
    private(set) var filaments: [PresetEntry] = []
    private(set) var processes: [PresetEntry] = []
    private(set) var selection: PresetSelection = .empty {
        didSet { if selection != oldValue { configRevision += 1 } }
    }
    private(set) var isSelecting = false
    /// Selected machine's print volume; nil until presets are ready.
    private(set) var printVolume: PrintVolume?
    /// Project plate type (`curr_bed_type`); nil until presets are ready.
    private(set) var bedType: BedTypeState?
    private var bedTypeMemory = BedTypeMemory.load()
    /// Per-kind edited (working) and selected-system config dumps. Diffing the
    /// two is how the editor detects modified values — engine truth, no
    /// client-side default tables.
    private(set) var editedConfigs: [PresetKind: [String: String]] = [:] {
        didSet { if editedConfigs != oldValue { configRevision += 1 } }
    }
    /// Advances when the settings a slice would use change (a value, a
    /// preset selection): a finished slice compares it to know whether its
    /// G-code still belongs to what is on screen.
    private(set) var configRevision = 0
    /// Advances when every queued edit has been answered.
    private(set) var editsSettled = 0
    @ObservationIgnored private var queuedEdits: [Task<Void, Never>] = []
    private(set) var systemConfigs: [PresetKind: [String: String]] = [:]

    /// Desktop "Migrate Filament Presets": what the prompt lists.
    struct LegacyFilamentPrompt: Identifiable, Equatable {
        let id = UUID()
        let presets: [EnginePresets.LegacyFilamentPreset]
        /// Asked for from the File menu; the launch check also offers
        /// "Don't remind me again".
        let byUser: Bool
    }
    /// The outcome of a check or a migration, shown once.
    struct LegacyFilamentNotice: Identifiable, Equatable {
        let id = UUID()
        let message: String
    }
    /// The Orca Cloud account whose user presets are loaded (desktop
    /// "preset_folder"); "" = the signed-out, default folder.
    private(set) var accountID = ""
    private(set) var legacyFilamentPrompt: LegacyFilamentPrompt?
    private(set) var legacyFilamentNotice: LegacyFilamentNotice?
    private static let legacyFilamentDontRemindKey = "preset.legacyFilamentsDontRemind"

    init(status: StatusCenter) {
        self.status = status
        let loaded = PresetStore.loadInstalledSets()
        installedPrinters = loaded.0
        installedFilaments = loaded.1
    }

    private static func loadInstalledSets() -> (Set<String>, Set<String>) {
        let defaults = UserDefaults.standard
        let printers = Set(
            (defaults.stringArray(forKey: Self.installedPrintersKey)) ?? [])
        let filaments = Set(
            (defaults.stringArray(forKey: Self.installedFilamentsKey)) ?? [])
        return (printers, filaments)
    }

    var isReady: Bool {
        if case .ready = phase { return true }
        return false
    }

    var engineForSlicing: EnginePresets? { engine }

    /// `account`: the signed-in Orca Cloud account id whose preset folder
    /// to load, or "" (signed out). A Retry reloads the same folder.
    func load(account requestedAccount: String? = nil) async {
        let account = requestedAccount ?? accountID
        switch phase {
        case .idle, .failed:
            break
        case .loading, .ready:
            return
        }
        phase = .loading
        // Recorded before the load so a Retry asks for the same folder.
        accountID = account
        status.report(.presets, "presets: loading…")
        let stored = PresetSelection(
            machine: UserDefaults.standard.string(
                forKey: DefaultsKey.machine
            ) ?? "",
            filament: UserDefaults.standard.string(
                forKey: DefaultsKey.filament
            ) ?? "",
            process: UserDefaults.standard.string(
                forKey: DefaultsKey.process
            ) ?? ""
        )
        let memory = bedTypeMemory
        let result = await BackgroundWork.run(operation: "load presets") {
            let dataDirectory = try EnginePaths.preparePresetDataDirectory()
            try EngineRuntime.setResourcesDirectory(
                EnginePaths.bundledResourcesDirectory.path
            ).get()
            let engine = try EnginePresets.create(
                dataDir: dataDirectory.path,
                account: account
            ).get()
            let machines = try engine.entries(kind: .machine).get()
            let filaments = try engine.entries(kind: .filament).get()
            let processes = try engine.entries(kind: .process).get()
            let defaults = PresetSelection(
                machine: try engine.current(kind: .machine).get(),
                filament: try engine.current(kind: .filament).get(),
                process: try engine.current(kind: .process).get()
            )

            var selected = defaults
            var warning: AppFailure?
            var notice: String?
            // The engine decides whether a stored selection still exists: a
            // system preset renamed by a profile update answers to its old
            // name, so the names are read back after selecting. Anything it
            // does not find is the fresh-install default triple ("Default
            // Printer" & co, which are not listed presets) or presets that no
            // longer exist: keep the engine defaults either way.
            if stored.isComplete {
                do {
                    try engine.select(
                        machine: stored.machine,
                        filament: stored.filament,
                        process: stored.process
                    ).get()
                    selected = PresetSelection(
                        machine: try engine.current(kind: .machine).get(),
                        filament: try engine.current(kind: .filament).get(),
                        process: try engine.current(kind: .process).get()
                    )
                } catch let error as BridgeError where error.status == .notFound {
                    notice = "stored preset no longer available; using engine defaults"
                } catch let error as BridgeError
                    where error.status == .invalidConfiguration {
                    // Explicit recovery for a rejected combination: retain
                    // the engine defaults and report the typed rejection.
                    warning = .bridge(error)
                }
            }
            // Compatibility flags are correct for whatever is selected.
            let refreshedProcesses = try engine.entries(kind: .process).get()
            let volume = try engine.printVolume().get()
            let (bedType, staleBedType) = try BedTypeMemory.apply(
                memory[selected.machine], engine: engine
            )
            if staleBedType, warning == nil {
                warning = .invariant(
                    operation: "restore plate type",
                    diagnostic: "remembered plate type is no longer offered by \(selected.machine)"
                )
            }
            var edited: [PresetKind: [String: String]] = [:]
            var system: [PresetKind: [String: String]] = [:]
            for kind in [PresetKind.machine, .filament, .process] {
                edited[kind] = try engine.configDump(kind: kind, edited: true).get()
                system[kind] = try engine.configDump(kind: kind, edited: false).get()
            }
            return PresetLoadPayload(
                engine: engine,
                machines: machines,
                filaments: filaments,
                processes: refreshedProcesses,
                selection: selected,
                printVolume: volume,
                bedType: bedType,
                editedConfigs: edited,
                systemConfigs: system,
                filamentSlots: try engine.filamentSlots().get(),
                warning: warning,
                notice: notice
            )
        }

        switch result {
        case .success(let payload):
            engine = payload.engine
            machines = payload.machines
            filaments = payload.filaments
            processes = payload.processes
            filamentSlots = payload.filamentSlots
            selection = payload.selection
            printVolume = payload.printVolume
            bedType = payload.bedType
            rememberBedType(payload.bedType, machine: payload.selection.machine)
            editedConfigs = payload.editedConfigs
            systemConfigs = payload.systemConfigs
            persist(payload.selection)
            phase = .ready
            if let warning = payload.warning {
                status.report(
                    .presets,
                    "stored preset rejected; using engine defaults — " +
                        warning.localizedDescription
                )
            } else if let notice = payload.notice {
                status.report(.presets, notice)
            } else {
                status.report(.presets, "presets: ready")
            }
            await checkLegacyFilaments(byUser: false)
        case .failure(let failure):
            phase = .failed(failure)
            status.report(.presets, failure: failure)
        }
    }

    // MARK: Filament preset migration (desktop GUI_App::check_legacy_user_filament_presets)

    /// Looks for user filament presets that lost printers in the OrcaSlicer
    /// 2.5 profile restructure and offers to migrate them. The launch check
    /// stays quiet when there is nothing to do or the user asked not to be
    /// reminded; the File menu check always answers.
    func checkLegacyFilaments(byUser: Bool) async {
        guard let engine, isReady else {
            if byUser {
                status.report(.presets, "filament preset check blocked: presets are not ready")
            }
            return
        }
        if !byUser,
           UserDefaults.standard.bool(forKey: Self.legacyFilamentDontRemindKey) {
            return
        }
        guard legacyFilamentPrompt == nil else { return }
        let result = await BackgroundWork.run(operation: "check filament presets") {
            try engine.legacyFilaments().get()
        }
        switch result {
        case .success(let legacy):
            if !legacy.isEmpty {
                legacyFilamentPrompt = LegacyFilamentPrompt(presets: legacy, byUser: byUser)
            } else if byUser {
                legacyFilamentNotice = LegacyFilamentNotice(
                    message: "All your filament presets are available on the printers they were made for."
                )
            }
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    func dismissLegacyFilamentPrompt(dontRemind: Bool) {
        if dontRemind {
            UserDefaults.standard.set(true, forKey: Self.legacyFilamentDontRemindKey)
        }
        legacyFilamentPrompt = nil
    }

    func dismissLegacyFilamentNotice() {
        legacyFilamentNotice = nil
    }

    /// Backs the user presets up and writes the lost printers back into the
    /// listed presets; the outcome messages are desktop's.
    func migrateLegacyFilaments() async {
        legacyFilamentPrompt = nil
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "filament preset migration blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "migrate filament presets") {
            try engine.migrateLegacyFilaments().get()
        }
        switch result {
        case .success(let migration):
            let backupName = URL(fileURLWithPath: migration.backup).lastPathComponent
            let message: String
            if migration.found == 0 {
                message = "All your filament presets are available on the printers they were made for."
            } else if migration.backup.isEmpty {
                message = "Your presets could not be backed up, so they were not migrated."
            } else if !migration.locked {
                message = "The user presets folder could not be locked, so nothing was migrated. " +
                    "Try again later from File > Migrate Filament Presets."
            } else if migration.failed.count >= migration.found {
                message = "Your filament presets could not be migrated. A backup of your presets " +
                    "was saved in the app's data folder as \(backupName)."
            } else {
                _ = await refreshFromEngine()
                var text = "Your filament presets were migrated. Select them again in the filament " +
                    "list where you used them.\n\nA backup of your presets was saved in the app's " +
                    "data folder as \(backupName)."
                if !migration.failed.isEmpty {
                    text += "\n\nThese presets could not be migrated:\n" +
                        migration.failed.joined(separator: "\n")
                }
                message = text
                status.report(.presets, "filament presets migrated")
            }
            legacyFilamentNotice = LegacyFilamentNotice(message: message)
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    // MARK: Orca Cloud account folder and profile sync (ABI v44)

    /// Why a preset-folder switch or a cloud pull did not run.
    private func cloudBlockReason() -> String? {
        if engine == nil || !isReady { return "presets are not loaded yet" }
        if isSelecting { return "presets are busy" }
        if isEngineBusy { return "a slice is running" }
        return nil
    }

    /// Desktop sign-in/sign-out: shows the user presets of `account` (""
    /// = signed out) instead of the current folder's. The engine reloads its
    /// bundle, so the last selection is re-applied where those presets still
    /// exist; unsaved edits are dropped. Returns nil on success, else why
    /// the switch did not happen.
    func applyAccount(_ account: String) async -> String? {
        if account == accountID { return nil }
        if let blocked = cloudBlockReason() { return blocked }
        guard let engine else { return "presets are not loaded yet" }
        isSelecting = true
        defer { isSelecting = false }
        let stored = selection
        let memory = bedTypeMemory
        let result = await BackgroundWork.run(operation: "switch preset folder") {
            try engine.setAccount(account).get()
            var reselected = false
            if stored.isComplete {
                do {
                    try engine.select(
                        machine: stored.machine,
                        filament: stored.filament,
                        process: stored.process
                    ).get()
                    reselected = true
                } catch let error as BridgeError
                    where error.status == .notFound || error.status == .invalidConfiguration {
                    // The other folder does not have that selection: the
                    // engine defaults of the reload stand.
                    reselected = false
                }
            }
            let machine = try engine.current(kind: .machine).get()
            _ = try BedTypeMemory.apply(memory[machine], engine: engine)
            return reselected
        }
        switch result {
        case .success:
            accountID = account
            _ = await refreshFromEngine()
            status.report(
                .presets,
                account.isEmpty ? "presets: signed-out folder loaded" : "presets: account folder loaded"
            )
            return nil
        case .failure(let failure):
            status.report(.presets, failure: failure)
            return failure.localizedDescription
        }
    }

    /// Applies an Orca Cloud pull (the account's complete profile set) as
    /// desktop does and refreshes every listing.
    func applyCloudPull(
        _ body: String, taking take: [EnginePresets.CloudPullReport.Profile] = []
    ) async -> Result<EnginePresets.CloudPullReport, AppFailure> {
        if let blocked = cloudBlockReason() {
            return .failure(.invariant(operation: "sync presets", diagnostic: blocked))
        }
        guard let engine, !accountID.isEmpty else {
            return .failure(.invariant(
                operation: "sync presets", diagnostic: "no account folder is loaded"))
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "sync presets") {
            try engine.applyCloudPull(json: body, taking: take).get()
        }
        if case .success = result {
            _ = await refreshFromEngine()
        }
        return result
    }

    /// Presets made or changed here since the last sync; empty when signed
    /// out or while the engine is taken.
    func cloudPending() async -> [EnginePresets.CloudUpload] {
        guard cloudBlockReason() == nil, let engine, !accountID.isEmpty else { return [] }
        let result = await BackgroundWork.run(operation: "list changed presets") {
            try engine.cloudPending().get()
        }
        switch result {
        case .success(let list):
            return list
        case .failure(let failure):
            status.report(.presets, failure: failure)
            return []
        }
    }

    /// Records what the cloud answered to an upload; nil when it worked.
    func cloudPushed(_ upload: EnginePresets.CloudUpload, updatedTime: Int64) async -> String? {
        guard let engine, let kind = upload.kind else { return "the presets are not available" }
        let result = await BackgroundWork.run(operation: "record the upload") {
            try engine.cloudPushed(
                kind: kind, name: upload.name, id: upload.id, updatedTime: updatedTime).get()
        }
        if case .failure(let failure) = result { return failure.localizedDescription }
        return nil
    }

    /// The cloud's id of a user preset, "" when it is only on this device.
    func cloudID(kind: PresetKind, name: String) async -> String {
        guard cloudBlockReason() == nil, let engine, !accountID.isEmpty else { return "" }
        let result = await BackgroundWork.run(operation: "read preset id") {
            try engine.cloudID(kind: kind, name: name).get()
        }
        if case .success(let id) = result { return id }
        return ""
    }

    /// What the calibration dialogs show about the current presets.
    func calibrationInfo() async -> EnginePresets.CalibrationInfo? {
        guard let engine, isReady else { return nil }
        let result = await BackgroundWork.run(operation: "read calibration info") {
            try engine.calibrationInfo().get()
        }
        switch result {
        case .success(let info):
            return info
        case .failure(let failure):
            status.report(.presets, failure: failure)
            return nil
        }
    }

    /// A calibration test changed the edited presets: read them again.
    func reloadAfterCalibration() async {
        isSelecting = true
        defer { isSelecting = false }
        _ = await refreshFromEngine()
    }

    /// Selects the preset of `kind`. Returns whether the engine committed
    /// the selection (the caller of the Transfer continuation needs to know
    /// before re-applying captured values).
    @discardableResult
    func select(kind: PresetKind, name: String) async -> Bool {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "preset selection blocked: presets are busy")
            return false
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return false
        }
        // Value snapshots for the nonisolated background closure.
        let current = selection
        let memory = bedTypeMemory
        isSelecting = true
        let result = await BackgroundWork.run(operation: "select presets") {
            switch kind {
            case .machine:
                // Desktop printer change: the engine resolves a compatible
                // process and filament (machine-declared defaults while the
                // selection is still a default preset, then
                // update_compatible(Always)).
                try engine.selectMachine(name).get()
            case .filament:
                try engine.select(
                    machine: current.machine,
                    filament: name,
                    process: current.process
                ).get()
            case .process:
                try engine.select(
                    machine: current.machine,
                    filament: current.filament,
                    process: name
                ).get()
            }
            // The engine owns the resulting triple (a machine change may swap
            // the filament and process); the client never guesses.
            let selected = PresetSelection(
                machine: try engine.current(kind: .machine).get(),
                filament: try engine.current(kind: .filament).get(),
                process: try engine.current(kind: .process).get()
            )
            let bedType = try BedTypeMemory.apply(
                memory[selected.machine], engine: engine
            )
            // Selection changes invalidate process compatibility, the bed,
            // and the edited/system config pair (selecting resets the edited
            // working copy). Re-read engine state; the client never guesses.
            var edited: [PresetKind: [String: String]] = [:]
            var system: [PresetKind: [String: String]] = [:]
            for kind in [PresetKind.machine, .filament, .process] {
                edited[kind] = try engine.configDump(kind: kind, edited: true).get()
                system[kind] = try engine.configDump(kind: kind, edited: false).get()
            }
            return (
                selected,
                try engine.entries(kind: .process).get(),
                try engine.printVolume().get(),
                edited,
                system,
                bedType,
                try engine.filamentSlots().get()
            )
        }
        isSelecting = false
        switch result {
        case .success((
            let selected,
            let refreshedProcesses,
            let volume,
            let edited,
            let system,
            let bed,
            let slots
        )):
            selection = selected
            // A printer change may swap the filament of every slot.
            filamentSlots = slots
            processes = refreshedProcesses
            printVolume = volume
            bedType = bed.0
            if bed.stale {
                bedTypeMemory[selected.machine] = nil
                BedTypeMemory.store(bedTypeMemory)
                status.report(.presets, failure: .invariant(
                    operation: "restore plate type",
                    diagnostic: "remembered plate type is no longer offered by \(selected.machine)"
                ))
            }
            editedConfigs = edited
            systemConfigs = system
            persist(selected)
            status.report(.presets, "presets: selection ready")
            return true
        case .failure(let failure):
            status.report(.presets, failure: failure)
            return false
        }
    }

    // MARK: Preset switch with value transfer (desktop "Transfer")

    /// What a transfer applied and what the new preset refused.
    private struct TransferOutcome: Sendable {
        let edited: [String: String]
        let system: [String: String]
        let rejected: [(key: String, message: String)]
    }

    /// Desktop preset-switch dialog "Transfer" continuation: capture the
    /// modified keys' serialized values from the edited dump, perform the
    /// selection (which resets the edited working copy), then re-apply the
    /// captured values onto the NEW selection's edited preset via setValue
    /// and refresh the dumps. Keys the new preset family does not define
    /// are rejected by the engine (`unknown configuration key`) — those are
    /// collected and reported so the rest of the transfer still lands:
    /// best-effort by design, never silently dropped.
    func selectTransferringModifications(kind: PresetKind, name: String) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "preset selection blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        // Values BEFORE the switch. A "modified" key with no edited value
        // (present in the system dump only) carries nothing to re-apply.
        let edited = editedConfigs[kind] ?? [:]
        let modified = modifiedKeys(in: kind)
        let captured: [(key: String, value: String)] = modified
            .sorted()
            .compactMap { key in edited[key].map { (key: key, value: $0) } }
        let untransferrable = modified.count - captured.count
        // The plain selection; its own failure already reached the banner.
        guard await select(kind: kind, name: name) else { return }
        guard !captured.isEmpty else {
            status.report(
                .presets,
                "presets: selection ready" +
                    (untransferrable > 0 ? " (\(untransferrable) modified key(s) had no edited value)" : " (nothing to transfer)")
            )
            return
        }
        let result = await BackgroundWork.run(operation: "transfer preset values") {
            () -> TransferOutcome in
            var rejected: [(key: String, message: String)] = []
            for pair in captured {
                switch engine.setValue(
                    kind: kind, key: pair.key, serializedValue: pair.value
                ) {
                case .success:
                    break
                case .failure(let error):
                    rejected.append((key: pair.key, message: error.message))
                }
            }
            return TransferOutcome(
                edited: try engine.configDump(kind: kind, edited: true).get(),
                system: try engine.configDump(kind: kind, edited: false).get(),
                rejected: rejected
            )
        }
        switch result {
        case .success(let outcome):
            editedConfigs[kind] = outcome.edited
            systemConfigs[kind] = outcome.system
            let transferred = captured.count - outcome.rejected.count
            if outcome.rejected.isEmpty {
                status.report(
                    .presets,
                    "presets: selection ready — \(transferred) value(s) transferred" +
                        (untransferrable > 0 ? " (\(untransferrable) modified key(s) had no edited value)" : "")
                )
            } else {
                // The new preset does not offer every captured key: the
                // transfer is partial and says so, by key.
                let refused = outcome.rejected.map { $0.key }
                    .sorted().joined(separator: ", ")
                status.report(.presets, failure: .invariant(
                    operation: "transfer preset values",
                    diagnostic: "\(transferred) of \(captured.count) value(s) transferred; not offered by \"\(name)\": \(refused)"
                ))
            }
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    // MARK: Exclusive engine sessions (project open/save)

    /// Runs `body` while preset edits/selection are blocked — for operations
    /// that read or replace the engine preset session from another store.
    func withExclusiveSession(_ body: () async -> Void) async {
        guard isReady, !isSelecting else {
            status.report(.presets, "preset session busy")
            return
        }
        isSelecting = true
        await body()
        isSelecting = false
    }

    /// Re-reads every listing, the selection, bed, plate type and dumps from
    /// the engine after an external replacement of the session (project
    /// open). Only valid inside `withExclusiveSession`.
    func reloadFromEngine() async {
        precondition(isSelecting, "reloadFromEngine requires an exclusive preset session")
        if await refreshFromEngine() {
            status.report(.presets, "presets: project settings loaded")
        }
    }

    // MARK: Preset visibility (desktop Setup Wizard: installed sets)

    /// Desktop ConfigWizard parity: the wizard's printer/filament
    /// checkboxes persist "installed" sets (appconfig `material=true`),
    /// and every preset list shows ONLY installed system presets (user and
    /// project presets always show). Empty set = unconfigured = show all.
    private static let installedPrintersKey = "presets.installedPrinters"
    private static let installedFilamentsKey = "presets.installedFilaments"

    private(set) var installedPrinters: Set<String>
    private(set) var installedFilaments: Set<String>

    var isConfigured: Bool {
        !installedPrinters.isEmpty || !installedFilaments.isEmpty
    }

    private func loadInstalled() -> (Set<String>, Set<String>) {
        let defaults = UserDefaults.standard
        let printers = Set(
            (defaults.stringArray(forKey: Self.installedPrintersKey)) ?? [])
        let filaments = Set(
            (defaults.stringArray(forKey: Self.installedFilamentsKey)) ?? [])
        return (printers, filaments)
    }

    func setInstalled(printers: Set<String>, filaments: Set<String>) {
        installedPrinters = printers
        installedFilaments = filaments
        UserDefaults.standard.set(Array(printers), forKey: Self.installedPrintersKey)
        UserDefaults.standard.set(Array(filaments), forKey: Self.installedFilamentsKey)
    }

    /// The preset lists everyone consumes: system presets filtered to the
    /// installed sets (when configured); user/project always visible.
    func visibleEntries(for kind: PresetKind) -> [PresetEntry] {
        let source: [PresetEntry]
        switch kind {
        case .machine: source = machines
        case .filament: source = filaments
        case .process: source = processes
        }
        guard isConfigured else { return source }
        let installed: Set<String>
        switch kind {
        case .machine: installed = installedPrinters
        case .filament: installed = installedFilaments
        case .process: return source  // processes have no wizard set
        }
        return source.filter { $0.origin != .system || installed.contains($0.name) }
    }

    // MARK: Multi-filament (desktop Sidebar filament list, ABI v31)

    private(set) var filamentSlots: [EnginePresets.FilamentSlot] = []

    var filamentCount: Int { filamentSlots.count }

    private func refreshFilamentSlots() async {
        guard let engine else {
            filamentSlots = []
            return
        }
        let result = await BackgroundWork.run(operation: "load filament slots") {
            try engine.filamentSlots().get()
        }
        switch result {
        case .success(let slots): filamentSlots = slots
        case .failure(let failure):
            // Never silently empty the filament bar — the typed failure
            // reaches the user like every other engine error.
            filamentSlots = []
            status.report(.presets, failure: failure)
        }
    }

    func addFilament() async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "add filament blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let targetCount = filamentSlots.count + 1
        let result = await BackgroundWork.run(operation: "add filament") {
            try engine.setFilamentCount(targetCount).get()
        }
        switch result {
        case .success:
            await refreshFilamentSlots()
            status.report(.presets, "filament added (slot \(filamentSlots.count))")
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    func removeFilament(slot: Int) async {
        guard let engine, isReady, !isSelecting, filamentSlots.count > 1,
              slot >= 0, slot < filamentSlots.count else {
            status.report(.presets, "remove filament blocked")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let targetCount = filamentSlots.count - 1
        let result = await BackgroundWork.run(operation: "remove filament") {
            try engine.setFilamentCount(targetCount).get()
        }
        switch result {
        case .success:
            await refreshFilamentSlots()
            status.report(.presets, "filament removed (slot \(slot + 1))")
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    func selectFilamentPreset(slot: Int, name: String) async {
        guard let engine, isReady, !isSelecting,
              slot >= 0, slot < filamentSlots.count else {
            status.report(.presets, "filament preset change blocked")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "select filament preset") {
            try engine.selectFilament(slot: slot, presetName: name).get()
        }
        switch result {
        case .success:
            await refreshFilamentSlots()
            status.report(.presets, "slot \(slot + 1): \(name)")
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    func setFilamentColour(slot: Int, colour: String) async {
        guard let engine, isReady, !isSelecting,
              slot >= 0, slot < filamentSlots.count else {
            status.report(.presets, "filament colour change blocked")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "set filament colour") {
            try engine.setFilamentColour(slot: slot, colour: colour).get()
        }
        switch result {
        case .success:
            await refreshFilamentSlots()
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    // MARK: User presets (desktop Save / Delete preset)

    func origin(of kind: PresetKind) -> PresetOrigin? {
        let name: String
        let entries: [PresetEntry]
        switch kind {
        case .machine: name = selection.machine; entries = machines
        case .filament: name = selection.filament; entries = filaments
        case .process: name = selection.process; entries = processes
        }
        return entries.first { $0.name == name }?.origin
    }

    func saveUserPreset(kind: PresetKind, name: String, detach: Bool) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "save preset blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "save user preset") {
            try engine.saveUser(kind: kind, name: name, detach: detach).get()
        }
        switch result {
        case .success:
            if await refreshFromEngine() {
                status.report(.presets, "preset saved: \(name)")
            }
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    func deleteUserPreset(kind: PresetKind, name: String) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "delete preset blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "delete user preset") {
            try engine.deleteUser(kind: kind, name: name).get()
        }
        switch result {
        case .success:
            if await refreshFromEngine() {
                status.report(.presets, "preset deleted: \(name)")
            }
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    /// Re-reads every listing, the selection, bed, plate type and dumps.
    private func refreshFromEngine() async -> Bool {
        guard let engine else { return false }
        let result = await BackgroundWork.run(operation: "reload presets") {
            let machines = try engine.entries(kind: .machine).get()
            let filaments = try engine.entries(kind: .filament).get()
            let processes = try engine.entries(kind: .process).get()
            let selection = PresetSelection(
                machine: try engine.current(kind: .machine).get(),
                filament: try engine.current(kind: .filament).get(),
                process: try engine.current(kind: .process).get()
            )
            var edited: [PresetKind: [String: String]] = [:]
            var system: [PresetKind: [String: String]] = [:]
            for kind in [PresetKind.machine, .filament, .process] {
                edited[kind] = try engine.configDump(kind: kind, edited: true).get()
                system[kind] = try engine.configDump(kind: kind, edited: false).get()
            }
            let slots = try engine.filamentSlots().get()
            return PresetLoadPayload(
                engine: engine,
                machines: machines,
                filaments: filaments,
                processes: processes,
                selection: selection,
                printVolume: try engine.printVolume().get(),
                bedType: try engine.bedType().get(),
                editedConfigs: edited,
                systemConfigs: system,
                filamentSlots: slots,
                warning: nil
            )
        }
        switch result {
        case .success(let payload):
            machines = payload.machines
            filaments = payload.filaments
            processes = payload.processes
            selection = payload.selection
            printVolume = payload.printVolume
            bedType = payload.bedType
            editedConfigs = payload.editedConfigs
            systemConfigs = payload.systemConfigs
            filamentSlots = payload.filamentSlots
            // Project/external presets are session-only: persist a selection
            // only when every preset survives a relaunch.
            let pairs: [([PresetEntry], String)] = [
                (payload.machines, payload.selection.machine),
                (payload.filaments, payload.selection.filament),
                (payload.processes, payload.selection.process),
            ]
            let durable: Bool = pairs.allSatisfy { entries, name in
                let entry: PresetEntry? = entries.first { $0.name == name }
                if let entry {
                    return entry.origin == .system || entry.origin == .user
                }
                return false
            }
            if durable { persist(payload.selection) }
            return true
        case .failure(let failure):
            status.report(.presets, failure: failure)
            return false
        }
    }

    // MARK: Preset creation (desktop Create Printer/Filament Preset, ABI v41)

    /// Desktop "Create Filament Preset": clones `base` (nil = the selected
    /// filament) with vendor/type overrides and saves it as a user preset
    /// (the engine activates it), then refreshes the lists and selects it.
    /// Returns whether the new preset is selected.
    @discardableResult
    func createFilament(
        base: String?,
        name: String,
        vendor: String,
        filamentType: String
    ) async -> Bool {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "create filament blocked: presets are busy")
            return false
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return false
        }
        isSelecting = true
        let result = await BackgroundWork.run(operation: "create filament preset") {
            try engine.createFilament(
                base: base,
                name: name,
                vendor: vendor.isEmpty ? nil : vendor,
                filamentType: filamentType.isEmpty ? nil : filamentType
            ).get()
        }
        isSelecting = false
        switch result {
        case .success:
            guard await refreshFromEngine() else { return false }
            status.report(.presets, "filament preset created: \(name)")
            return await select(kind: .filament, name: name)
        case .failure(let failure):
            status.report(.presets, failure: failure)
            return false
        }
    }

    /// Desktop "Create Printer Preset": clones `base` (nil = the selected
    /// machine) with model/variant/nozzle overrides; the engine also clones
    /// the selected process and filament presets with `compatible_printers`
    /// carrying the new printer (the counts are reported). The new presets
    /// are user presets and the machine is selected. Returns whether the
    /// new printer is selected.
    @discardableResult
    func createPrinter(
        base: String?,
        name: String,
        model: String,
        variant: String,
        nozzleDiameters: [Double]
    ) async -> Bool {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "create printer blocked: presets are busy")
            return false
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return false
        }
        isSelecting = true
        let result = await BackgroundWork.run(operation: "create printer preset") {
            try engine.createPrinter(
                base: base,
                name: name,
                model: model,
                variant: variant,
                nozzleDiameters: nozzleDiameters
            ).get()
        }
        isSelecting = false
        switch result {
        case .success(let counts):
            guard await refreshFromEngine() else { return false }
            status.report(
                .presets,
                "printer preset created: \(name) \u{00b7} cloned " +
                    "\(counts.filaments) filament and \(counts.processes) process preset(s)"
            )
            return await select(kind: .machine, name: name)
        case .failure(let failure):
            status.report(.presets, failure: failure)
            return false
        }
    }

    // MARK: Bed geometry refresh (machine change subset)

    /// Re-reads the engine's print volume — the same bed-geometry refresh a
    /// preset-picker machine change performs (RootView observes `printVolume`
    /// and re-syncs the plate grid). The engine volume follows the SELECTED
    /// machine preset: an edited-but-unsaved bed shape reaches slicing
    /// immediately (full_config merges edited presets) but the plate grid
    /// only after "Save as preset…" (saving activates the user preset) or a
    /// machine re-selection.
    func refreshMachineGeometry() async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "bed geometry refresh blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        let result = await BackgroundWork.run(operation: "reload bed geometry") {
            try engine.printVolume().get()
        }
        switch result {
        case .success(let volume):
            printVolume = volume
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    // MARK: Plate type (desktop sidebar "Plate type")

    func setBedType(_ value: Int32) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "plate type change blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        let machine = selection.machine
        let result = await BackgroundWork.run(operation: "set plate type") {
            try engine.setBedType(value).get()
            return try engine.bedType().get()
        }
        switch result {
        case .success(let state):
            bedType = state
            bedTypeMemory[machine] = state.current
            BedTypeMemory.store(bedTypeMemory)
            status.update(.presets, "presets: plate type set")
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    private func rememberBedType(_ state: BedTypeState, machine: String) {
        guard bedTypeMemory[machine] != nil, bedTypeMemory[machine] != state.current else { return }
        // Stale memory (value no longer offered): drop it; load() reported it.
        bedTypeMemory[machine] = nil
        BedTypeMemory.store(bedTypeMemory)
    }

    // MARK: Config import/export (ABI v35)

    /// The last preset export directory (Share menu target).
    private(set) var lastExportDirectory: URL?

    /// Desktop "Export preset bundle": the current selection as json files
    /// under `Documents/Exports/presets-N/`.
    func exportCurrentConfigs() async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "export blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "export presets") { () -> URL in
            let base = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask
            )[0].appendingPathComponent("Exports", isDirectory: true)
            try FileManager.default.createDirectory(
                at: base, withIntermediateDirectories: true)
            var directory = base.appendingPathComponent("presets", isDirectory: true)
            var ordinal = 2
            while FileManager.default.fileExists(atPath: directory.path) {
                directory = base.appendingPathComponent(
                    "presets-\(ordinal)", isDirectory: true)
                ordinal += 1
            }
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let count = try engine.exportConfigs(
                to: directory.path, includeSystem: true).get()
            guard count > 0 else {
                throw AppFailure.invariant(
                    operation: "export presets",
                    diagnostic: "no presets were exported")
            }
            return directory
        }
        switch result {
        case .success(let directory):
            lastExportDirectory = directory
            status.report(.presets, "presets exported to Files \u{25b8} Exports \u{25b8} \(directory.lastPathComponent)")
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    /// Imports ONE preset json (kind inferred from its keys). Session entry —
    /// the user keeps it by saving it as a user preset.
    func importPreset(at url: URL) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "import blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "import preset") { () -> String in
            let name = try engine.importPreset(from: url.path).get()
            return "preset \u{201c}\(name)\u{201d} imported — save it to keep it"
        }
        switch result {
        case .success(let note):
            if await refreshFromEngine() {
                status.report(.presets, note)
            }
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    /// Imports a vendor config bundle (`<Vendor>.json` picked inside the
    /// bundle folder; siblings carry the presets). Non-destructive.
    func importBundle(at vendorJSON: URL) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "import blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "import bundle") { () -> String in
            let count = try engine.importBundle(from: vendorJSON.path).get()
            return "\(count) bundle preset(s) imported — save presets to keep them"
        }
        switch result {
        case .success(let note):
            if await refreshFromEngine() {
                status.report(.presets, note)
            }
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    /// Desktop "Import Configs" (legacy INI): applies the INI onto the
    /// edited presets per kind and saves each as a user preset (selected).
    /// The picked file is copied into the sandbox first (the engine needs a
    /// plain readable path; the picker URL is security-scoped).
    func importLegacyIni(at url: URL) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "import blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        isSelecting = true
        defer { isSelecting = false }
        let result = await BackgroundWork.run(operation: "import ini") { () -> String in
            let sandboxURL = try EnginePaths.copyImportIntoSandbox(url, kind: "ini")
            let count = try engine.importIni(path: sandboxURL.path).get()
            return "imported \(count) preset(s) from \(url.lastPathComponent)"
        }
        switch result {
        case .success(let note):
            if await refreshFromEngine() {
                status.report(.presets, note)
            }
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    // MARK: Multi-filament merge (desktop sidebar "Merge with")

    /// Desktop filament-bar "Merge with…" (GUI_Factories.cpp
    /// create_filament_action_menu → Sidebar::change_filament →
    /// delete_filament) re-assigns a slot's extruders across the DOCUMENT
    /// and drops the slot — a document-level operation that lives outside
    /// this store (DocumentStore / Plate tab). What the PRESET layer
    /// implements here (documented scope): a user preset built from
    /// `baseName` whose VECTOR-VALUED options carry the concatenation of
    /// base's and `mergeName`'s values (filament_colour, filament_type,
    /// filament_diameter… — slot A's entries then slot B's, exactly how a
    /// multi-filament preset stores one value per slot), saved as `newName`
    /// (detached) and selected. Scalar options keep the base value; enum/
    /// point vectors are not merged (their serialized forms are not
    /// joinable). Returns whether the merged preset was created.
    @discardableResult
    func mergeFilaments(baseName: String, mergeName: String, newName: String) async -> Bool {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "merge filament blocked: presets are busy")
            return false
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return false
        }
        guard baseName != mergeName else {
            status.report(.presets, failure: .invariant(
                operation: "merge filament presets",
                diagnostic: "a preset cannot be merged with itself"))
            return false
        }
        let current = selection
        isSelecting = true
        let result = await BackgroundWork.run(operation: "merge filament presets") { () -> Int in
            // Capture BOTH presets' pristine values: selecting resets the
            // edited copy, so each select+dump pair reads one preset.
            try engine.select(
                machine: current.machine, filament: mergeName, process: current.process
            ).get()
            let mergeDump = try engine.configDump(kind: .filament, edited: false).get()
            try engine.select(
                machine: current.machine, filament: baseName, process: current.process
            ).get()
            let baseDump = try engine.configDump(kind: .filament, edited: false).get()
            // Plan every concatenation BEFORE writing any value (schema-
            // derived: only vector options of joinable types).
            var planned: [(key: String, value: String)] = []
            for (key, baseValue) in baseDump.sorted(by: { $0.key < $1.key }) {
                guard let mergeValue = mergeDump[key],
                      !baseValue.isEmpty, !mergeValue.isEmpty,
                      let joined = Self.joinedFilamentVector(key: key, baseValue, mergeValue)
                else { continue }
                planned.append((key: key, value: joined))
            }
            do {
                for entry in planned {
                    try engine.setValue(
                        kind: .filament, key: entry.key, serializedValue: entry.value
                    ).get()
                }
            } catch {
                // Explicit recovery: a mid-apply failure would leave the
                // base preset's edited copy half-merged — restore it from
                // its selection, then surface the typed failure. A failing
                // reset does not mask the merge error below.
                if case .failure(let resetError) = engine.resetKind(.filament) {
                    throw AppFailure.bridge(resetError)
                }
                throw error
            }
            try engine.saveUser(kind: .filament, name: newName, detach: true).get()
            return planned.count
        }
        isSelecting = false
        switch result {
        case .success(let count):
            guard await refreshFromEngine() else { return false }
            status.report(.presets, "merged preset saved: \(newName) (\(count) per-slot option(s))")
            return await select(kind: .filament, name: newName)
        case .failure(let failure):
            status.report(.presets, failure: failure)
            return false
        }
    }

    /// Joins the serialized values of one VECTOR option (ConfigOptionType
    /// bit 0x4000) of two filament presets: strings concatenate with ';' —
    /// the cstyle separator upstream's escape_strings_cstyle emits —
    /// numeric/bool vectors with ','. Enum and point vectors return nil
    /// (their serialized forms are not concatenatable).
    private nonisolated static func joinedFilamentVector(
        key: String, _ baseValue: String, _ mergeValue: String
    ) -> String? {
        guard case .success(let index) = ConfigSchema.index,
              let option = index[key]
        else { return nil }
        let vectorBit = 0x4000
        guard option.type & vectorBit != 0 else { return nil }
        switch option.type & ~vectorBit {
        case 3:  // coString base type → ConfigOptionStrings
            return "\(baseValue);\(mergeValue)"
        case 1, 2, 4, 5, 8:  // float / int / percent / floatOrPercent / bool
            return "\(baseValue),\(mergeValue)"
        default:
            return nil
        }
    }

    // MARK: Desktop-parity config overrides

    /// Writes a serialized override into the edited preset of `kind` and
    /// refreshes the engine dumps for that kind.
    func setValue(
        kind: PresetKind,
        key: String,
        serializedValue: String
    ) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "setting change blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        let result = await BackgroundWork.run(operation: "set config value") {
            try engine.setValue(
                kind: kind,
                key: key,
                serializedValue: serializedValue
            ).get()
            return (
                try engine.configDump(kind: kind, edited: true).get(),
                try engine.configDump(kind: kind, edited: false).get()
            )
        }
        switch result {
        case .success((let edited, let system)):
            editedConfigs[kind] = edited
            systemConfigs[kind] = system
            status.update(.presets, "presets: \(key) modified")
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    /// `setValue` for editor rows: edits run one after another, in the
    /// order they were made, and `settleEdits` waits for them.
    func queueValue(kind: PresetKind, key: String, serializedValue: String) {
        let previous = queuedEdits.last
        queuedEdits.append(Task {
            await previous?.value
            await setValue(kind: kind, key: key, serializedValue: serializedValue)
            queuedEdits.removeFirst()
            if queuedEdits.isEmpty { editsSettled += 1 }
        })
    }

    /// Returns once every edit queued so far has reached the engine.
    func settleEdits() async {
        while let last = queuedEdits.last { await last.value }
    }

    /// Restores one key of the edited preset of `kind` from its selection.
    func resetValue(kind: PresetKind, key: String) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "value reset blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        let result = await BackgroundWork.run(operation: "reset config value") {
            try engine.resetValue(kind: kind, key: key).get()
            return (
                try engine.configDump(kind: kind, edited: true).get(),
                try engine.configDump(kind: kind, edited: false).get()
            )
        }
        switch result {
        case .success((let edited, let system)):
            editedConfigs[kind] = edited
            systemConfigs[kind] = system
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    /// Restores the whole edited preset of `kind` from its selection.
    func resetKind(_ kind: PresetKind) async {
        guard let engine, isReady, !isSelecting else {
            status.report(.presets, "reset blocked: presets are busy")
            return
        }
        guard !isEngineBusy else {
            status.report(.presets, "presets: locked while slicing — available again when the slice finishes")
            return
        }
        let result = await BackgroundWork.run(operation: "reset preset kind") {
            try engine.resetKind(kind).get()
            return (
                try engine.configDump(kind: kind, edited: true).get(),
                try engine.configDump(kind: kind, edited: false).get()
            )
        }
        switch result {
        case .success((let edited, let system)):
            editedConfigs[kind] = edited
            systemConfigs[kind] = system
            status.update(.presets, "presets: modifications reset")
        case .failure(let failure):
            status.report(.presets, failure: failure)
        }
    }

    /// Engine-derived membership: an option belongs to a preset kind when the
    /// kind's selected system presets actually define the key — no
    /// client-side desktop page tables to drift.
    func definesKey(_ key: String, kind: PresetKind) -> Bool {
        systemConfigs[kind]?[key] != nil
    }

    func modifiedKeys(in kind: PresetKind) -> Set<String> {
        guard let edited = editedConfigs[kind],
              let system = systemConfigs[kind] else { return [] }
        var modified = Set<String>()
        for (key, value) in edited where system[key] != value {
            modified.insert(key)
        }
        for key in system.keys where edited[key] == nil {
            modified.insert(key)
        }
        return modified
    }

    func names(for kind: PresetKind) -> [PresetEntry] {
        switch kind {
        case .machine: return machines
        case .filament: return filaments
        case .process: return processes
        }
    }

    func selectedName(for kind: PresetKind) -> String {
        switch kind {
        case .machine: return selection.machine
        case .filament: return selection.filament
        case .process: return selection.process
        }
    }

    private func persist(_ selection: PresetSelection) {
        UserDefaults.standard.set(
            selection.machine,
            forKey: DefaultsKey.machine
        )
        UserDefaults.standard.set(
            selection.filament,
            forKey: DefaultsKey.filament
        )
        UserDefaults.standard.set(
            selection.process,
            forKey: DefaultsKey.process
        )
    }
}
