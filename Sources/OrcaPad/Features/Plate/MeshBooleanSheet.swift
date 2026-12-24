// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import OrcaBridge
import SwiftUI

struct BooleanTarget: Identifiable, Equatable {
    let objectID: ObjectID
    var id: UInt64 { objectID.rawValue }
}

/// Desktop's Mesh Boolean gizmo: two parts of an object become one. The
/// parts are chosen from lists instead of by clicking them.
struct MeshBooleanSheet: View {
    let object: SceneObject

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var operation = MeshBooleanOperation.union
    @State private var source: VolumeID?
    @State private var tool: VolumeID?
    @State private var deletesInput = false
    @State private var isWorking = false
    @State private var failed = false

    private var isReady: Bool { source != nil && tool != nil && source != tool }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Operation", selection: $operation) {
                    ForEach(MeshBooleanOperation.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Section {
                    partPicker(operation == .difference ? "Subtract from" : "Part 1", $source)
                    partPicker(operation == .difference ? "Subtract with" : "Part 2", $tool)
                    if operation != .union {
                        Toggle("Delete input", isOn: $deletesInput)
                    }
                } footer: {
                    if operation != .union {
                        Text("“Delete input” removes the second part afterwards.")
                    }
                }
                if failed {
                    Label(
                        "Unable to perform boolean operation on selected parts",
                        systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            .navigationTitle("Mesh Boolean")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView()
                    } else {
                        Button(operation.label) { run() }.disabled(!isReady)
                    }
                }
            }
        }
        .tint(DesktopTheme.accent)
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(isWorking)
        .onAppear {
            source = object.volumes.first?.id
            tool = object.volumes.dropFirst().first?.id
        }
    }

    private func partPicker(_ title: String, _ choice: Binding<VolumeID?>) -> some View {
        Picker(title, selection: choice) {
            ForEach(object.volumes) { volume in
                Text(volume.name).tag(Optional(volume.id))
            }
        }
    }

    private func run() {
        guard let source, let tool else { return }
        isWorking = true
        failed = false
        Task {
            let done = await environment.document.booleanVolumes(
                objectID: object.id, source: source, tool: tool,
                operation: operation, deleteTool: operation == .union || deletesInput)
            isWorking = false
            if done { dismiss() } else { failed = true }
        }
    }
}
