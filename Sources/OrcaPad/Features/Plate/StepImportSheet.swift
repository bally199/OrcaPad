// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// Desktop's STEP import dialog (StepMeshDialog): how finely curves are
/// turned into triangles.
struct StepImportSheet: View {
    let fileName: String
    let importer: StepImport

    @State private var options: StepImport.Options
    @State private var dontShowAgain = false

    init(fileName: String, importer: StepImport) {
        self.fileName = fileName
        self.importer = importer
        _options = State(initialValue: importer.remembered)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    slider(
                        "Linear Deflection", $options.linearDeflection, in: 0.001...0.1,
                        step: 0.001, digits: 3)
                    slider(
                        "Angle Deflection", $options.angleDeflection, in: 0.01...1,
                        step: 0.01, digits: 2)
                    Button("Reset to default") {
                        let split = options.splitsCompounds
                        options = StepImport.Options()
                        options.splitsCompounds = split
                    }
                } header: {
                    Text(fileName).textCase(nil)
                } footer: {
                    Text("Smaller linear and angular deflections result in higher-quality transformations but increase the processing time.")
                }
                Section {
                    Toggle("Split compound and compsolid into multiple objects", isOn: $options.splitsCompounds)
                    Toggle("Don't show again", isOn: $dontShowAgain)
                }
            }
            .navigationTitle("Step file import parameters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { importer.answer(nil) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK") { importer.answer(options, asksAgain: !dontShowAgain) }
                        .accessibilityIdentifier("step.ok")
                }
            }
        }
        .tint(DesktopTheme.accent)
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled()
    }

    private func slider(
        _ title: String, _ value: Binding<Double>, in range: ClosedRange<Double>,
        step: Double, digits: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title) {
                Text(value.wrappedValue.formatted(.number.precision(.fractionLength(digits))))
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step) { Text(title) }
        }
    }
}
