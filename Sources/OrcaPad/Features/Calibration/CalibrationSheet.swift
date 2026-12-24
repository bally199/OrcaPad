// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import OrcaBridge
import SwiftUI

/// The dialog of one calibration test: desktop's fields, defaults and
/// limits (src/slic3r/GUI/calib_dlg.cpp). OK replaces the project with the
/// test's model, as on desktop.
struct CalibrationSheet: View {
    let test: CalibrationTest
    /// The test is on the plate.
    let onStarted: () -> Void

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var form = CalibrationForm()
    @State private var info: EnginePresets.CalibrationInfo?
    @State private var isStarting = false
    @State private var problem: String?
    /// Desktop's question before a test that will not reach its end speed.
    @State private var question: Question?

    private struct Question: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let action: String
        let parameters: CalibrationParameters
    }

    var body: some View {
        NavigationStack {
            Form {
                if let info {
                    if info.isBelt {
                        Text("Calibration tests for belt printers are not supported here yet.")
                    } else {
                        CalibrationFields(test: test, form: $form, info: info)
                    }
                    Section {
                        if let guide = test.guide {
                            Link(destination: guide) { Label("Wiki Guide", systemImage: "book") }
                        }
                    } footer: {
                        Text("The test starts a new project and changes the current printer, filament and process settings for it. They are not saved: to get your own settings back, discard the changes in each preset's menu.")
                    }
                } else {
                    ProgressView()
                }
            }
            // Above the form: a row in it can be scrolled away or covered by
            // the keyboard.
            .safeAreaInset(edge: .top, spacing: 0) {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(DesktopTheme.cardBackground, in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .accessibilityIdentifier("calibration.problem")
                }
            }
            .navigationTitle(test.dialogTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isStarting {
                        ProgressView()
                    } else {
                        Button("OK") { confirm() }
                            .disabled(info == nil || info?.isBelt == true)
                            .accessibilityIdentifier("calibration.ok")
                    }
                }
            }
        }
        .modifier(SelectsNumbersOnFocus())
        .tint(DesktopTheme.accent)
        .interactiveDismissDisabled(isStarting)
        .task {
            let read = await environment.presets.calibrationInfo()
            guard let read else {
                dismiss()
                return
            }
            form = CalibrationForm(test: test, info: read)
            info = read
        }
        .alert(
            question?.title ?? "",
            isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
            presenting: question
        ) { asked in
            Button(asked.action) { start(asked.parameters) }
            Button("Cancel", role: .cancel) {}
        } message: { asked in
            Text(asked.message)
        }
    }

    private func confirm() {
        PendingEdits.shared.endEditing()
        problem = nil
        guard let info else { return }
        switch form.parameters(for: test, info: info) {
        case .failure(let refusal):
            problem = refusal.message
        case .success(let ready):
            var messages: [String] = []
            if let warning = ready.warning { messages.append(warning) }
            if environment.document.scene?.objects.isEmpty == false {
                messages.append("The objects on the plate are removed. Unsaved changes are lost.")
            }
            if messages.isEmpty {
                start(ready.parameters)
            } else {
                question = Question(
                    title: test.dialogTitle, message: messages.joined(separator: "\n\n"),
                    action: "Continue", parameters: ready.parameters)
            }
        }
    }

    private func start(_ parameters: CalibrationParameters) {
        isStarting = true
        Task {
            let failure = await environment.startCalibration(parameters, title: test.dialogTitle)
            isStarting = false
            if let failure {
                problem = failure
            } else {
                onStarted()
                dismiss()
            }
        }
    }
}

extension AppEnvironment {
    /// Puts a test on the plate; returns what to tell the user on failure.
    func startCalibration(_ parameters: CalibrationParameters, title: String) async -> String? {
        await commitPendingEdits()
        guard let engine = presets.engineForSlicing, presets.isReady, !presets.isEngineBusy else {
            return "The presets are busy. Try again when the slice has finished."
        }
        let json: String
        do {
            json = try parameters.json()
        } catch {
            return error.localizedDescription
        }
        let result = await document.startCalibration(
            parameters: json, title: title, presets: engine, bed: presets.printVolume)
        switch result {
        case .success(let notes):
            await presets.reloadAfterCalibration()
            if !notes.isEmpty { status.report(.document, notes.joined(separator: "\n")) }
            return nil
        case .failure(let failure):
            return failure.plainText
        }
    }
}
