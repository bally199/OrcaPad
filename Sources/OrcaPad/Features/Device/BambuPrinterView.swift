// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import OrcaBridge
import SwiftUI

/// The Device page of a Bambu Lab printer in LAN mode: such a printer has no
/// web interface, so this shows what it reports.
struct BambuPrinterView: View {
    let printer: PrinterStore.Record
    let onEdit: () -> Void

    @Environment(AppEnvironment.self) private var environment
    @State private var status: BambuLan.Status?
    @State private var problem: String?
    @State private var isCommanding = false
    @State private var stopConfirmation = false

    var body: some View {
        Group {
            if let status {
                ScrollView {
                    VStack(spacing: 12) {
                        if let problem { note(problem) }
                        jobCard(status)
                        temperatureCard(status)
                        if !status.trays.isEmpty || status.external?.type.isEmpty == false {
                            filamentCard(status)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                }
            } else if let problem {
                ContentUnavailableView {
                    Label("\(printer.name) is not available", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Edit printer", action: onEdit)
                }
            } else {
                ProgressView("Asking \(printer.name)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: printer) {
            status = nil
            problem = nil
            while !Task.isCancelled {
                await refresh()
                do {
                    try await Task.sleep(for: .seconds(problem == nil ? 5 : 10))
                } catch {
                    break  // the page went away
                }
            }
        }
        .confirmationDialog("Stop this print?", isPresented: $stopConfirmation, titleVisibility: .visible) {
            Button("Stop the print", role: .destructive) { send(.stop) }
        } message: {
            Text("A stopped print cannot be continued.")
        }
    }

    private func refresh() async {
        do {
            let answer = try await environment.plugins.bambuStatus(printer)
            guard !Task.isCancelled else { return }
            status = answer
            problem = nil
            environment.printers.setPhase(.online, for: printer.name)
        } catch {
            guard !Task.isCancelled else { return }
            problem = error.localizedDescription
            environment.printers.setPhase(.offline, for: printer.name)
        }
    }

    private func send(_ command: BambuLan.Command) {
        isCommanding = true
        Task {
            do {
                try await environment.plugins.bambuCommand(command, printer)
                await refresh()
            } catch {
                problem = error.localizedDescription
            }
            isCommanding = false
        }
    }

    // MARK: Cards

    private func card(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesktopTheme.panelBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesktopTheme.separator))
    }

    private func note(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func jobCard(_ status: BambuLan.Status) -> some View {
        card(status.model) {
            HStack {
                Text(status.stateText)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(status.isPrinting ? DesktopTheme.accentText : Color.primary)
                Spacer()
                if status.isPrinting {
                    Text("\(status.percent) %").font(.title3.monospacedDigit())
                }
            }
            if !status.job.isEmpty {
                Text(status.job).foregroundStyle(.secondary).lineLimit(2)
            }
            if status.isPrinting {
                ProgressView(value: Double(min(max(status.percent, 0), 100)), total: 100)
                    .tint(DesktopTheme.accent)
                HStack {
                    if status.layers > 0 { Text("Layer \(status.layer) of \(status.layers)") }
                    Spacer()
                    if status.minutesLeft > 0 {
                        Text("\(Duration.seconds(status.minutesLeft * 60).formatted(.units(allowed: [.hours, .minutes]))) left")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    if status.state == "PAUSE" {
                        Button("Resume") { send(.resume) }.buttonStyle(.borderedProminent)
                    } else {
                        Button("Pause") { send(.pause) }.buttonStyle(.bordered)
                    }
                    Button("Stop", role: .destructive) { stopConfirmation = true }.buttonStyle(.bordered)
                    if isCommanding { ProgressView() }
                }
                .disabled(isCommanding)
            }
            if status.error != 0 {
                note("The printer reports error \(Self.errorCode(status.error)). See its screen.")
            }
        }
    }

    /// As the printer's screen writes it: 0300-8003.
    static func errorCode(_ value: Int) -> String {
        let hex = String(format: "%08X", UInt32(truncatingIfNeeded: value))
        return "\(hex.prefix(4))-\(hex.suffix(4))"
    }

    private func temperatureCard(_ status: BambuLan.Status) -> some View {
        card("Temperatures") {
            temperature("Nozzle", status.nozzle, status.nozzleTarget)
            temperature("Bed", status.bed, status.bedTarget)
            if status.chamber > 5 { temperature("Chamber", status.chamber, 0) }
        }
    }

    private func temperature(_ name: String, _ value: Double, _ target: Double) -> some View {
        LabeledContent(name) {
            Text(
                target > 0
                    ? "\(Int(value.rounded())) / \(Int(target.rounded())) °C"
                    : "\(Int(value.rounded())) °C")
                .monospacedDigit()
        }
    }

    private func filamentCard(_ status: BambuLan.Status) -> some View {
        card("Filament") {
            ForEach(status.trays + (status.external.map { $0.type.isEmpty ? [] : [$0] } ?? [])) { tray in
                HStack(spacing: 10) {
                    BambuSwatch(colour: tray.colour)
                    Text(tray.label).monospaced()
                    Text(tray.name.isEmpty ? tray.type : tray.name).foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
    }
}

struct BambuSwatch: View {
    let colour: String

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(Color(hex: colour) ?? .gray)
            .frame(width: 22, height: 22)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DesktopTheme.outline))
    }
}

/// Desktop's "Send print job to" dialog for a Bambu printer in LAN mode.
struct BambuSendSheet: View {
    let printer: PrinterStore.Record

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var status: BambuLan.Status?
    @State private var options = BambuLan.PrintOptions()
    /// Filament index -> tray.
    @State private var trays: [Int] = []
    @State private var phase = Phase.ready
    @State private var job = ""
    @State private var progress: BambuLan.Progress?

    private enum Phase: Equatable {
        case ready
        case preparing
        case sending
        case done(BambuLan.Sent)
        case failed(String)
    }

    private var slots: [EnginePresets.FilamentSlot] { environment.presets.filamentSlots }
    private var isWorking: Bool { phase == .preparing || phase == .sending }

    private var choices: [BambuLan.Tray] {
        (status?.trays ?? []) + [
            BambuLan.Tray(
                slot: BambuLan.Tray.externalSlot, label: "External spool",
                type: status?.external?.type ?? "", colour: status?.external?.colour ?? "", name: ""),
        ]
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Plate", value: environment.document.currentPlate?.name ?? "—")
                    LabeledContent("Printer", value: printer.name)
                    Toggle("Start print after upload", isOn: $options.starts)
                    if options.starts {
                        Toggle("Bed levelling", isOn: $options.levelsBed)
                        Toggle("Flow dynamics calibration", isOn: $options.calibratesFlow)
                        Toggle("Timelapse", isOn: $options.recordsTimelapse)
                    }
                }
                .disabled(isWorking)
                if options.starts {
                    Section("Filament") {
                        ForEach(Array(slots.enumerated()), id: \.offset) { index, slot in
                            filamentRow(index, slot)
                        }
                    }
                    .disabled(isWorking)
                }
                Section {
                    sendRow
                } footer: {
                    outcome
                }
            }
            .navigationTitle("Send print job")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(isWorking)
                }
            }
        }
        .tint(DesktopTheme.accent)
        .interactiveDismissDisabled(isWorking)
        .task { await readTrays() }
    }

    private func filamentRow(_ index: Int, _ slot: EnginePresets.FilamentSlot) -> some View {
        Picker(selection: Binding(
            get: { trays.indices.contains(index) ? trays[index] : BambuLan.Tray.externalSlot },
            set: { if trays.indices.contains(index) { trays[index] = $0 } }
        )) {
            ForEach(choices) { tray in Text(tray.title).tag(tray.slot) }
        } label: {
            HStack(spacing: 10) {
                BambuSwatch(colour: slot.colour)
                Text("\(index + 1) · \(slot.presetName)").lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private var sendRow: some View {
        if isWorking {
            VStack(alignment: .leading, spacing: 8) {
                if let progress, progress.size > 0 {
                    ProgressView(value: Double(progress.sent), total: Double(progress.size))
                    Text(progress.step == "starting" ? "Starting the print…" : "Uploading…")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(phase == .preparing ? "Slicing the plate…" : "Connecting…")
                    }
                }
                if phase == .sending, progress?.step != "starting" {
                    Button("Cancel", role: .destructive) { cancel() }
                }
            }
        } else {
            Button {
                Task { await send() }
            } label: {
                Label(options.starts ? "Print" : "Send", systemImage: "paperplane.fill")
            }
            .disabled(environment.document.isBusy || environment.presets.engineForSlicing == nil)
            .accessibilityIdentifier("bambu.send")
        }
    }

    @ViewBuilder
    private var outcome: some View {
        switch phase {
        case .done(let sent):
            Label(
                sent.started ? "Uploaded; the print is starting." : "\(sent.file) is on the printer.",
                systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .ready, .preparing, .sending:
            EmptyView()
        }
    }

    /// The printer's trays, and for each filament the best match: same
    /// material, then the nearest colour.
    private func readTrays() async {
        trays = slots.map { _ in BambuLan.Tray.externalSlot }
        do {
            let answer = try await environment.plugins.bambuStatus(printer)
            status = answer
            trays = slots.map { slot in
                Self.bestTray(for: slot, material: Self.material(of: slot.presetName), in: answer.trays)?.slot
                    ?? BambuLan.Tray.externalSlot
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    static func material(of preset: String) -> String {
        let name = preset.uppercased()
        let known = ["PLA-CF", "PETG-CF", "PET-CF", "PA-CF", "PA6-CF", "PPS-CF", "PETG", "PCTG", "PLA", "ABS", "ASA", "TPU", "PVA", "HIPS", "PC", "PA"]
        return known.first { name.contains($0) } ?? ""
    }

    static func bestTray(
        for slot: EnginePresets.FilamentSlot, material: String, in trays: [BambuLan.Tray]
    ) -> BambuLan.Tray? {
        let same = trays.filter { !material.isEmpty && $0.type.uppercased().hasPrefix(material) }
        return same.min { distance($0.colour, slot.colour) < distance($1.colour, slot.colour) }
    }

    private static func distance(_ a: String, _ b: String) -> Int {
        func parts(_ text: String) -> [Int] {
            let hex = text.drop { $0 == "#" }.prefix(6)
            guard hex.count == 6, let value = Int(hex, radix: 16) else { return [0, 0, 0] }
            return [value >> 16 & 255, value >> 8 & 255, value & 255]
        }
        return zip(parts(a), parts(b)).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
    }

    private func send() async {
        guard let engine = environment.presets.engineForSlicing else { return }
        phase = .preparing
        progress = nil
        await environment.commitPendingEdits()
        let plate = (environment.document.currentPlate?.index ?? 0) + 1
        let name = environment.defaultProjectName
        guard let file = await environment.document.exportGcode3mfCurrentPlate(
            projectName: name, presets: engine, bed: environment.currentBed)
        else {
            phase = .failed("The plate could not be sliced for the printer. The message at the top says why.")
            return
        }
        job = UUID().uuidString
        phase = .sending
        let current = job
        let watcher = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(400))
                    progress = try await environment.plugins.bambuProgress(current)
                } catch {
                    return
                }
            }
        }
        defer { watcher.cancel() }
        do {
            let sent = try await environment.plugins.bambuSend(
                file, name: "\(name)_plate_\(plate)", plate: plate, trays: trays, options: options,
                job: current, to: printer)
            phase = .done(sent)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func cancel() {
        let current = job
        Task {
            do {
                try await environment.plugins.bambuCancel(current)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}
