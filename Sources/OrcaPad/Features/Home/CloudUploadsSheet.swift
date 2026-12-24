// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import OrcaBridge
import SwiftUI

/// The presets made or changed on this device, waiting to be uploaded to
/// the Orca Cloud account, and the ones that also changed there.
struct CloudUploadsSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var isUploading = false

    private var cloud: OrcaCloudStore { environment.cloud }

    private var canUploadAll: Bool {
        cloud.pending.contains { upload in
            switch cloud.uploads[upload.id] {
            case .conflict, .deletedInCloud, .working: false
            case .failed, nil: true
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(cloud.pending) { row($0) }
                } footer: {
                    Text("Desktop OrcaSlicer gets these on its next sync. Nothing in your account is replaced without asking.")
                }
            }
            .overlay {
                if cloud.pending.isEmpty {
                    ContentUnavailableView(
                        "Everything is uploaded", systemImage: "checkmark.icloud",
                        description: Text("Your account has all presets of this device."))
                }
            }
            .navigationTitle("Upload presets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isUploading {
                        ProgressView()
                    } else {
                        Button("Upload all") {
                            isUploading = true
                            Task {
                                await environment.uploadAllPresets()
                                isUploading = false
                            }
                        }
                        .disabled(!canUploadAll)
                    }
                }
            }
        }
        .tint(DesktopTheme.accent)
        .interactiveDismissDisabled(isUploading)
        .task { await environment.refreshCloudPending() }
    }

    private func row(_ upload: EnginePresets.CloudUpload) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(upload.name)
                    Text("\(Self.kindName(upload.type)) · \(upload.isNew ? "new" : "changed")")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                switch cloud.uploads[upload.id] {
                case .working:
                    ProgressView()
                case .failed, nil:
                    Button("Upload") { push(upload) }
                        .buttonStyle(.bordered)
                        .disabled(isUploading)
                case .conflict, .deletedInCloud:
                    EmptyView()
                }
            }
            switch cloud.uploads[upload.id] {
            case .conflict:
                question("This preset was also changed in the cloud since your last sync.")
                HStack {
                    Button("Keep mine") { push(upload, force: true) }
                    Button("Take the cloud's") {
                        Task {
                            await environment.syncCloudPresets(
                                taking: [.init(name: upload.name, type: upload.type, reason: nil)])
                        }
                    }
                }
                .buttonStyle(.bordered)
            case .deletedInCloud:
                question("This preset was deleted in the cloud since your last sync.")
                HStack {
                    Button("Upload it again") { push(upload, force: true) }
                    Button("Delete it here", role: .destructive) {
                        guard let kind = upload.kind else { return }
                        Task {
                            await environment.deletePreset(kind: kind, name: upload.name, cloudID: "")
                        }
                    }
                }
                .buttonStyle(.bordered)
            case .failed(let message):
                question(message)
            case .working, nil:
                EmptyView()
            }
        }
        .padding(.vertical, 2)
    }

    private func question(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.orange)
    }

    private func push(_ upload: EnginePresets.CloudUpload, force: Bool = false) {
        Task {
            await environment.uploadPreset(upload, force: force)
            await environment.refreshCloudPending()
        }
    }

    private static func kindName(_ type: String) -> String {
        switch type {
        case "printer": "Printer"
        case "filament": "Filament"
        default: "Process"
        }
    }
}
