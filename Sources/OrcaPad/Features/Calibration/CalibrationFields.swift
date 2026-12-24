// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import OrcaBridge
import SwiftUI

/// The fields of one calibration dialog.
struct CalibrationFields: View {
    let test: CalibrationTest
    @Binding var form: CalibrationForm
    let info: EnginePresets.CalibrationInfo

    private var isRepRap: Bool { info.flavor == "reprap" }

    var body: some View {
        switch test {
        case .temperature: temperature
        case .maxFlowrate:
            Section("Settings") {
                NumberRow("Start volumetric speed", $form.start, unit: "mm³/s", id: "start")
                NumberRow("End volumetric speed", $form.end, unit: "mm³/s", id: "end")
                NumberRow("Step", $form.step, unit: "mm³/s", id: "step")
            }
        case .pressureAdvance: pressureAdvance
        case .flowRatio: flowRatio
        case .retraction:
            Section("Settings") {
                NumberRow("Start retraction length", $form.start, unit: "mm", id: "start")
                NumberRow("End retraction length", $form.end, unit: "mm", id: "end")
                NumberRow("Step", $form.step, unit: "mm", id: "step")
            }
        case .cornering: cornering
        case .shapingFrequency: shapingFrequency
        case .shapingDamping: shapingDamping
        case .vfa: vfa
        }
    }

    @ViewBuilder
    private var temperature: some View {
        Section {
            Picker("Filament type", selection: $form.filament) {
                ForEach(CalibrationForm.Filament.allCases) { Text($0.rawValue).tag($0) }
            }
            .onChange(of: form.filament) { form.setFilamentRange() }
        }
        Section {
            NumberRow("Start temp", $form.start, unit: "℃", id: "start")
            NumberRow("End temp", $form.end, unit: "℃", id: "end")
            LabeledContent("Temp step", value: "5 ℃")
            scaleToggle
        } header: {
            Text("Settings")
        } footer: {
            scaleNote
        }
    }

    @ViewBuilder
    private var pressureAdvance: some View {
        Section {
            Picker("Extruder type", selection: $form.isBowden) {
                Text("DDE").tag(false)
                Text("Bowden").tag(true)
            }
            Picker("Method", selection: $form.method) {
                ForEach(CalibrationForm.Method.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("calibration.method")
        }
        .onChange(of: form.isBowden) { form.setAdvanceRange() }
        .onChange(of: form.method) { form.setAdvanceRange() }
        Section("Settings") {
            NumberRow("Start PA", $form.start, id: "start")
            NumberRow("End PA", $form.end, id: "end")
            NumberRow("PA step", $form.step, id: "step")
            Toggle("Print numbers", isOn: $form.numbers)
                .disabled(form.method != .line)
        }
        if form.method == .pattern {
            Section {
                ListRow("Accelerations", $form.accelerations, unit: "mm/s²")
                ListRow("Speeds", $form.speeds, unit: "mm/s")
            } footer: {
                Text("Comma-separated lists; one pattern is printed for each pair. Left empty, the values of your process are used.")
            }
        }
    }

    @ViewBuilder
    private var flowRatio: some View {
        Section("Calibration Test Type") {
            Picker("Calibration Test Type", selection: $form.flowTest) {
                ForEach(CalibrationForm.FlowTest.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        Section("Settings") {
            Picker("Top Surface Pattern", selection: $form.isMonotonic) {
                Text("Archimedean Chords").tag(false)
                Text("Monotonic").tag(true)
            }
        }
    }

    @ViewBuilder
    private var cornering: some View {
        modelSection(["Ringing Tower", "Fast Tower", "SCV-V2"])
        Section {
            let unit = info.usesJunctionDeviation ? "mm" : "mm/s"
            NumberRow("Start", $form.start, unit: unit, id: "start")
            NumberRow("End", $form.end, unit: unit, id: "end")
        } header: {
            Text("Cornering settings")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Note: Lower values = sharper corners but slower speeds.")
                if info.flavor == "marlin2" {
                    Text(info.usesJunctionDeviation
                        ? "Marlin 2 Junction Deviation detected: To test Classic Jerk, set 'Maximum Junction Deviation' in Motion ability to 0."
                        : "Marlin 2 Classic Jerk detected: To test Junction Deviation, set 'Maximum Junction Deviation' in Motion ability to a value > 0.")
                } else if isRepRap {
                    Text("RepRap detected: Jerk in mm/s. OrcaSlicer will convert the values to mm/min when necessary.")
                }
            }
        }
    }

    @ViewBuilder
    private var shapingFrequency: some View {
        modelSection(["Ringing Tower", "Fast Tower"])
        shaperSection
        Section {
            PairRow(isRepRap ? "Frequency (Start / End)" : "X Start / End", $form.xStart, $form.xEnd, unit: "Hz", id: "x")
            if !isRepRap {
                PairRow("Y Start / End", $form.yStart, $form.yEnd, unit: "Hz", id: "y")
            }
            NumberRow("Damp", $form.start, id: "start")
        } header: {
            Text("Frequency settings")
        } footer: {
            Text("Recommended: Set Damp to 0. This will use the printer's default or saved value.")
        }
    }

    @ViewBuilder
    private var shapingDamping: some View {
        modelSection(["Ringing Tower", "Fast Tower"])
        shaperSection
        Section {
            if isRepRap {
                NumberRow("Frequency", $form.xStart, unit: "Hz", id: "x")
            } else {
                PairRow("Frequency X / Y", $form.xStart, $form.yStart, unit: "Hz", id: "x")
            }
            PairRow("Damp (Start / End)", $form.start, $form.end, id: "damp")
        } header: {
            Text("Frequency settings")
        } footer: {
            Text("Note: Use previously calculated frequencies.")
        }
    }

    @ViewBuilder
    private var vfa: some View {
        Section {
            NumberRow("Start speed", $form.start, unit: "mm/s", id: "start")
            NumberRow("End speed", $form.end, unit: "mm/s", id: "end")
            NumberRow("Step", $form.step, unit: "mm/s", id: "step")
            scaleToggle
            Toggle("Auto-adjust to max volumetric speed", isOn: $form.adjustsToFlow)
        } header: {
            Text("Settings")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                scaleNote
                Text("Auto-adjust lowers the layer height, and if that is not enough the end speed, when the filament's maximum volumetric speed would hold the tower back.")
            }
        }
    }

    private var scaleToggle: some View {
        Toggle("Auto-scale for nozzle", isOn: $form.isResized)
    }

    private var scaleNote: some View {
        Text("The model is designed for a 0.4 mm nozzle and 0.2 mm layers. Scaling (recommended) matches it to your nozzle.")
    }

    private func modelSection(_ names: [String]) -> some View {
        Section("Test model") {
            Picker("Test model", selection: $form.model) {
                ForEach(Array(names.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
            }
            .pickerStyle(.segmented)
        }
    }

    private var shaperSection: some View {
        Section {
            Picker("Input shaper type", selection: $form.shaper) {
                ForEach(info.shapers, id: \.self) { Text($0).tag($0) }
            }
        } footer: {
            switch info.flavor {
            case "marlin", "marlin2": Text("Marlin version => 2.1.2. Fixed-Time motion not yet implemented.")
            case "klipper": Text("Klipper version => 0.9.0")
            case "reprap": Text("RepRapFirmware version => 3.4.0. Check your firmware documentation for supported shaper types.")
            default: Text("Please ensure the selected type is compatible with your firmware version.")
            }
        }
    }
}

/// Label left, fields right; unlike LabeledContent, each field stays an
/// element of its own.
private struct FieldRow<Fields: View>: View {
    let label: String
    @ViewBuilder let fields: Fields

    init(_ label: String, @ViewBuilder fields: () -> Fields) {
        self.label = label
        self.fields = fields()
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(label).accessibilityHidden(true)
            Spacer(minLength: 8)
            fields
        }
    }
}

/// A labelled number with its unit.
private struct NumberRow: View {
    let label: String
    @Binding var text: String
    let unit: String
    let id: String

    init(_ label: String, _ text: Binding<String>, unit: String = "", id: String) {
        self.label = label
        _text = text
        self.unit = unit
        self.id = id
    }

    var body: some View {
        FieldRow(label) {
                NumberField(label: label, text: $text, id: id)
                if !unit.isEmpty { Text(unit).foregroundStyle(.secondary) }
        }
    }
}

/// Two numbers on one line (Start / End, X / Y).
private struct PairRow: View {
    let label: String
    @Binding var first: String
    @Binding var second: String
    let unit: String
    let id: String

    init(_ label: String, _ first: Binding<String>, _ second: Binding<String>, unit: String = "", id: String) {
        self.label = label
        _first = first
        _second = second
        self.unit = unit
        self.id = id
    }

    var body: some View {
        FieldRow(label) {
                NumberField(label: label, text: $first, id: id + ".1")
                Text("/").foregroundStyle(.secondary)
                NumberField(label: label, text: $second, id: id + ".2")
                if !unit.isEmpty { Text(unit).foregroundStyle(.secondary) }
        }
    }
}

private struct NumberField: View {
    let label: String
    @Binding var text: String
    let id: String

    var body: some View {
        TextField(label, text: $text, prompt: Text("0"))
            .keyboardType(.decimalPad)
            .multilineTextAlignment(.trailing)
            .textFieldStyle(.roundedBorder)
            .frame(width: 84)
            .labelsHidden()
            .accessibilityLabel(label)
            .accessibilityIdentifier("calibration.\(id)")
    }
}

private struct ListRow: View {
    let label: String
    @Binding var text: String
    let unit: String

    init(_ label: String, _ text: Binding<String>, unit: String) {
        self.label = label
        _text = text
        self.unit = unit
    }

    var body: some View {
        FieldRow(label) {
                TextField(label, text: $text, prompt: Text("optional"))
                    .keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel(label)
                Text(unit).foregroundStyle(.secondary)
        }
    }
}
