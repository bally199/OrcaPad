// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI

/// Something the Prepare page has to present (it owns the pickers, the save
/// prompt and the object list), asked for from outside of it.
enum PlateRequest: Equatable, Sendable {
    case openProject
    case saveProject
    case importModel
    case importZip
    case objects
}

/// The desktop application's File menu, at the left end of the top bar and
/// available on every page. `perform` shows the Prepare page first when the
/// request needs it.
struct FileMenu: View {
    let onNewProject: () -> Void
    let onOpenProject: (URL) -> Void
    let onOpenModel: (URL) -> Void
    let onRequest: (PlateRequest) -> Void
    let onCalibrate: (CalibrationTest) -> Void
    let onPlugins: () -> Void
    let onPreferences: () -> Void
    let onAbout: () -> Void

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var document: DocumentStore { environment.document }
    private var isEmpty: Bool { document.scene?.objects.isEmpty != false }

    var body: some View {
        Menu {
            projectSection
            Divider()
            Menu {
                Button { onRequest(.importModel) } label: {
                    Label("Import model…", systemImage: "plus.square")
                }
                Button { onRequest(.importZip) } label: {
                    Label("Import zip…", systemImage: "doc.zipper")
                }
            } label: {
                Label("Import", systemImage: "square.and.arrow.down.on.square")
            }
            exportMenu
            Divider()
            editMenu
            Button { onRequest(.objects) } label: {
                Label("Objects…", systemImage: "list.bullet")
            }
            .disabled(isEmpty)
            Divider()
            // An iPad has room for desktop's own Calibration menu.
            if sizeClass != .regular {
                Menu {
                    CalibrationMenuItems(onSelect: onCalibrate)
                } label: {
                    Label("Calibration", systemImage: "gauge.with.needle")
                }
            }
            Button {
                Task { await environment.presets.checkLegacyFilaments(byUser: true) }
            } label: {
                Label("Migrate Filament Presets", systemImage: "arrow.triangle.2.circlepath")
            }
            Button(action: onPlugins) {
                Label("Plugins…", systemImage: "puzzlepiece.extension")
            }
            Button(action: onPreferences) {
                Label("Preferences…", systemImage: "gearshape")
            }
            Button(action: onAbout) {
                Label("About OrcaPad", systemImage: "info.circle")
            }
        } label: {
            HStack(spacing: 3) {
                Text("File")
                if sizeClass == .regular {
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.white.opacity(0.9))
            .padding(.horizontal, sizeClass == .regular ? 14 : 7)
            .frame(height: DesktopTheme.topBarHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(document.isBusy)
        .accessibilityIdentifier("menu.file")
    }

    @ViewBuilder
    private var projectSection: some View {
        Button(action: onNewProject) {
            Label("New project", systemImage: "doc.badge.plus")
        }
        Button { onRequest(.openProject) } label: {
            Label("Open project…", systemImage: "folder")
        }
        let projects = EnginePaths.recentProjects()
        let models = document.recentModels
        if !projects.isEmpty || !models.isEmpty {
            Menu {
                if !projects.isEmpty {
                    Section("Projects") {
                        ForEach(projects, id: \.absoluteString) { url in
                            Button(url.deletingPathExtension().lastPathComponent) {
                                onOpenProject(url)
                            }
                        }
                    }
                }
                if !models.isEmpty {
                    Section("Models") {
                        ForEach(models) { file in
                            Button(file.url.deletingPathExtension().lastPathComponent) {
                                onOpenModel(file.url)
                            }
                        }
                    }
                }
            } label: {
                Label("Recent files", systemImage: "clock.arrow.circlepath")
            }
        }
        Button { onRequest(.saveProject) } label: {
            Label("Save project…", systemImage: "square.and.arrow.down")
        }
        .disabled(isEmpty)
        if let project = document.lastSavedProject {
            ShareLink(item: project) {
                Label("Share \(project.lastPathComponent)", systemImage: "square.and.arrow.up")
            }
        }
    }

    private var exportMenu: some View {
        let name = environment.defaultProjectName
        return Menu {
            if let engine = environment.presets.engineForSlicing {
                Button {
                    Task {
                        await environment.commitPendingEdits()
                        await document.exportGcode3mfCurrentPlate(
                            projectName: name, presets: engine, bed: environment.currentBed)
                    }
                } label: {
                    Label("Plate sliced file (3MF)…", systemImage: "square.bottomthird.inset.filled")
                }
                Button {
                    Task {
                        await environment.commitPendingEdits()
                        await document.exportGcode3mf(
                            projectName: name, presets: engine, bed: environment.currentBed)
                    }
                } label: {
                    Label("All plates sliced file (3MF)…", systemImage: "internaldrive")
                }
            }
            Button {
                Task { await document.export3mf(projectName: name) }
            } label: {
                Label("Generic 3MF…", systemImage: "shippingbox")
            }
            if let selection = document.selection {
                Button {
                    Task {
                        await document.exportSTL(
                            objectID: selection.objectID,
                            objectName: document.scene?
                                .object(id: selection.objectID)?.name ?? "object")
                    }
                } label: {
                    Label("Selected object as STL…", systemImage: "cube")
                }
            }
            Button {
                Task { await document.exportAllSTL(projectName: name) }
            } label: {
                Label("All objects as one STL…", systemImage: "cube.fill")
            }
            Button {
                Task { await document.exportEachSTL() }
            } label: {
                Label("Each object as an STL…", systemImage: "square.grid.3x3")
            }
            Button {
                Task { await document.exportDRC(projectName: name, separately: false) }
            } label: {
                Label("All objects as one DRC…", systemImage: "cube.fill")
            }
            Button {
                Task { await document.exportDRC(projectName: name, separately: true) }
            } label: {
                Label("Each object as a DRC…", systemImage: "square.grid.3x3")
            }
            if let export = document.lastExport {
                ShareLink(item: export) {
                    Label("Share \(export.lastPathComponent)", systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        .disabled(isEmpty)
    }

    private var editMenu: some View {
        let nothingSelected = document.selection == nil
        return Menu {
            Button { Task { await document.undo() } } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .disabled(document.history?.canUndo != true)
            Button { Task { await document.redo() } } label: {
                Label("Redo", systemImage: "arrow.uturn.forward")
            }
            .disabled(document.history?.canRedo != true)
            Divider()
            Button { Task { await document.cutSelected() } } label: {
                Label("Cut", systemImage: "scissors")
            }
            .disabled(nothingSelected)
            Button { Task { await document.copySelected() } } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .disabled(nothingSelected)
            Button {
                let bed = environment.currentBed
                Task {
                    await document.pasteObject(
                        bedCenter: SIMD2(Double(bed.center.x), Double(bed.center.y)))
                }
            } label: {
                Label("Paste", systemImage: "clipboard")
            }
            Divider()
            Button { document.selectAll() } label: {
                Label("Select all", systemImage: "checkmark.circle")
            }
            .disabled(isEmpty)
        } label: {
            Label("Edit", systemImage: "pencil")
        }
    }
}
