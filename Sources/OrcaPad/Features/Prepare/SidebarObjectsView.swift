// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import OrcaBridge
import SwiftUI

/// The desktop sidebar's Process ▸ Objects side: the plates with their
/// objects and parts, and the setting overrides of the selected one. The
/// selection is the plate's own, so picking here and on the plate is the
/// same thing. Everything else an object offers stays in its long-press
/// menu and in the full Objects list.
struct SidebarObjectsView: View {
    @Environment(AppEnvironment.self) private var environment

    private var document: DocumentStore { environment.document }

    var body: some View {
        let objects = document.scene?.objects ?? []
        if objects.isEmpty {
            Text("No objects on the plate. Add or import a model to give it settings of its own.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(12)
        } else {
            VStack(spacing: 0) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(document.plates) { plate in
                            plateRows(plate, objects: objects)
                        }
                        let outside = objects.filter { plateIndex($0) < 0 }
                        if !outside.isEmpty {
                            plateTitle("Outside")
                            ForEach(outside) { objectRows($0) }
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .frame(maxHeight: 220)
                Rectangle().fill(DesktopTheme.separator).frame(height: 1)
                selectedSettings
            }
        }
    }

    private func plateIndex(_ object: SceneObject) -> Int {
        object.instances.first?.plate ?? -1
    }

    @ViewBuilder
    private func plateRows(_ plate: ScenePlate, objects: [SceneObject]) -> some View {
        plateTitle(plate.name.isEmpty ? "Plate \(plate.index + 1)" : plate.name)
        ForEach(objects.filter { plateIndex($0) == plate.index }) { objectRows($0) }
    }

    private func plateTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 8)
            .padding(.bottom, 4)
    }

    @ViewBuilder
    private func objectRows(_ object: SceneObject) -> some View {
        let selection = document.selection
        row(
            object.name, symbol: "cube", overrides: object.overrideCount, indent: 0,
            selected: selection?.objectID == object.id && selection?.volumeID == nil
        ) {
            document.select(objectID: object.id, instanceID: object.instances.first?.id)
        }
        if object.volumes.count > 1 {
            ForEach(object.volumes) { volume in
                row(
                    volume.name, symbol: volume.role.symbol,
                    overrides: volume.overrideCount, indent: 18,
                    selected: selection?.volumeID == volume.id
                ) {
                    guard let instanceID = object.instances.first?.id else { return }
                    document.selectVolume(
                        objectID: object.id, instanceID: instanceID, volumeID: volume.id)
                }
            }
        }
    }

    private func row(
        _ name: String, symbol: String, overrides: Int, indent: CGFloat,
        selected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(name)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if overrides > 0 {
                    Label("\(overrides)", systemImage: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundStyle(DesktopTheme.accentText)
                        .accessibilityLabel("\(overrides) setting overrides")
                }
            }
            .padding(.leading, 8 + indent)
            .padding(.trailing, 8)
            .frame(minHeight: 38)
            .background(
                selected ? DesktopTheme.accent.opacity(0.35) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var selectedSettings: some View {
        if let selection = document.selection,
           let object = document.scene?.object(id: selection.objectID) {
            ObjectSettingsSheet(
                objectID: object.id, volumeID: selection.volumeID,
                title: object.name, embedded: true)
                // Its loaded values belong to one object or part.
                .id("\(object.id.rawValue)-\(selection.volumeID?.rawValue ?? 0)")
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
        } else {
            Text("Select an object to see or change its own settings.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(12)
        }
    }
}
