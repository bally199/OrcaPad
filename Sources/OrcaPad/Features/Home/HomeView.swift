// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import OrcaBridge
import SwiftUI
import UniformTypeIdentifiers

/// The desktop Home page: start a project (new / open / import), reopen a
/// recent one, and the account card. Presentation only — every action is
/// handed to the root view, which owns tab switching and the
/// replace-current-plate confirmation.
struct HomeView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.openURL) private var openURL

    /// True while Home is the selected page (the recent list re-reads the
    /// Projects folder each time the page is shown).
    let isActive: Bool
    let onNewProject: () -> Void
    let onOpenProject: (URL) -> Void
    let onImportModels: ([URL]) -> Void

    private enum ImportMode { case project, models }

    @State private var importMode: ImportMode = .project
    @State private var importPresented = false
    @State private var recentProjects: [URL] = []
    @State private var cloudLoginPresented = false
    @State private var cloudUploadsPresented = false

    private static let projectTypes: [UTType] =
        [UTType(filenameExtension: "3mf", conformingTo: .data)].compactMap { $0 }
    private static let modelTypes = ModelFileTypes.all
    private static let manualURL = URL(string: "https://www.orcaslicer.com/wiki")

    var body: some View {
        Group {
            if sizeClass == .regular {
                HStack(spacing: 0) {
                    sideColumn
                        .frame(width: 280)
                        .background(DesktopTheme.panelBackground)
                    Rectangle().fill(DesktopTheme.separator).frame(width: 1)
                    ScrollView { mainColumn.padding(24) }
                        .withoutScrollEdgeEffect()
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        mainColumn
                        accountCard
                        manualLink
                    }
                    .padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DesktopTheme.canvasBackground.ignoresSafeArea())
        .fileImporter(
            isPresented: $importPresented,
            allowedContentTypes: importMode == .project ? Self.projectTypes : Self.modelTypes,
            allowsMultipleSelection: importMode == .models,
            onCompletion: handleImport
        )
        .onAppear { reloadRecents() }
        .onChange(of: isActive) { _, active in
            if active { reloadRecents() }
        }
    }

    // MARK: Columns

    private var sideColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            accountCard
            manualLink
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var mainColumn: some View {
        VStack(alignment: .leading, spacing: 22) {
            actions
            recentProjectsSection
            recentModelsSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Account

    private var accountCard: some View {
        let cloud = environment.cloud
        return VStack(alignment: .leading, spacing: 10) {
            Text("Orca Cloud")
                .font(.headline)
            if let account = cloud.account {
                HStack(spacing: 10) {
                    accountAvatar(account)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if !account.username.isEmpty {
                            Text("@" + account.username)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                syncStatus(cloud.sync)
                HStack(spacing: 10) {
                    Button("Sync now") {
                        Task { await environment.syncCloudPresets() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesktopTheme.accent)
                    .disabled(cloud.isWorking || cloud.sync == .working)
                    Button("Sign out") {
                        Task { await cloud.signOut() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(cloud.isWorking || cloud.sync == .working)
                }
                if !cloud.pending.isEmpty {
                    Button {
                        cloudUploadsPresented = true
                    } label: {
                        Label(
                            cloud.pending.count == 1
                                ? "1 preset changed here…" : "\(cloud.pending.count) presets changed here…",
                            systemImage: "icloud.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .tint(DesktopTheme.accent)
                    .accessibilityIdentifier("cloud.uploads")
                }
                Text("Your account's presets are downloaded to this device. Presets you change here are uploaded when you say so. Presets made while signed out are hidden while you are signed in, as on desktop.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Sign in with your Orca Cloud account to download your presets.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Sign in") { cloudLoginPresented = true }
                    .buttonStyle(.borderedProminent)
                    .tint(DesktopTheme.accent)
                    .disabled(cloud.isWorking)
            }
            if !cloudLoginPresented, let notice = cloud.notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.yellow)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesktopTheme.cardBackground, in: RoundedRectangle(cornerRadius: 10))
        .sheet(isPresented: $cloudLoginPresented) {
            OrcaCloudLoginSheet()
        }
        .sheet(isPresented: $cloudUploadsPresented) {
            CloudUploadsSheet()
        }
        // Presets are saved on another page.
        .task(id: isActive) {
            if isActive { await environment.refreshCloudPending() }
        }
    }

    // MARK: Preset sync

    @ViewBuilder
    private func syncStatus(_ phase: OrcaCloudStore.SyncPhase) -> some View {
        switch phase {
        case .idle:
            Text("Presets have not been synced yet.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .working:
            HStack(spacing: 8) {
                ProgressView()
                Text("Syncing presets…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            Text("Presets were not synced: \(message)")
                .font(.footnote)
                .foregroundStyle(.yellow)
                .fixedSize(horizontal: false, vertical: true)
        case .done(let report, let date):
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.syncSummary(report, at: date))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !report.skipped.isEmpty || !report.errors.isEmpty {
                    DisclosureGroup("\(report.skipped.count) could not be loaded") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(report.skipped.enumerated()), id: \.offset) { _, profile in
                                Text("\(profile.name) — \(profile.reason ?? "no reason given")")
                                    .font(.footnote)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !report.errors.isEmpty {
                                Text(report.errors)
                                    .font(.footnote)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                    }
                    .font(.footnote)
                    .tint(.yellow)
                    .foregroundStyle(.yellow)
                }
            }
        }
    }

    /// "Synced 14:02. 23 presets in your account: 3 new, 1 updated here."
    static func syncSummary(_ report: EnginePresets.CloudPullReport, at date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        var text = "Synced \(time). \(report.received) "
            + (report.received == 1 ? "preset" : "presets") + " in your account"
        var changes: [String] = []
        if !report.added.isEmpty { changes.append("\(report.added.count) new") }
        if !report.updated.isEmpty { changes.append("\(report.updated.count) updated") }
        if !report.removed.isEmpty { changes.append("\(report.removed.count) removed") }
        if !report.keptLocal.isEmpty {
            changes.append("\(report.keptLocal.count) newer on this device, kept")
        }
        text += changes.isEmpty ? "; nothing changed here." : ": " + changes.joined(separator: ", ") + "."
        return text
    }

    @ViewBuilder
    private func accountAvatar(_ account: OrcaCloudAccount) -> some View {
        let placeholder = Image(systemName: "person.crop.circle.fill")
            .resizable()
            .foregroundStyle(.secondary)
        Group {
            if let url = URL(string: account.avatarURL), url.scheme?.lowercased() == "https" {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(Circle())
    }

    @ViewBuilder
    private var manualLink: some View {
        if let url = Self.manualURL {
            Button {
                openURL(url)
            } label: {
                Label("User manual", systemImage: "book")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Start actions

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { actionButtons }
            VStack(alignment: .leading, spacing: 10) { actionButtons }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        Button {
            onNewProject()
        } label: {
            Label("New project", systemImage: "plus")
                .frame(minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .tint(DesktopTheme.accent)

        Button {
            importMode = .project
            importPresented = true
        } label: {
            Label("Open project", systemImage: "folder")
                .frame(minHeight: 32)
        }
        .buttonStyle(.bordered)

        Button {
            importMode = .models
            importPresented = true
        } label: {
            Label("Import model", systemImage: "square.and.arrow.down")
                .frame(minHeight: 32)
        }
        .buttonStyle(.bordered)
    }

    // MARK: Recents

    private var recentProjectsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recently opened")
                .font(.title3.weight(.semibold))
            if recentProjects.isEmpty {
                Text("Projects you save appear here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 170, maximum: 240), spacing: 14)],
                    alignment: .leading,
                    spacing: 14
                ) {
                    ForEach(recentProjects, id: \.absoluteString) { url in
                        Button {
                            onOpenProject(url)
                        } label: {
                            projectCard(url)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func projectCard(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Rectangle().fill(DesktopTheme.cardBackground)
                Image(systemName: "cube.transparent")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.secondary)
            }
            .frame(height: 104)
            VStack(alignment: .leading, spacing: 3) {
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if let date = Self.modificationDate(of: url) {
                    Text(date, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(DesktopTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var recentModelsSection: some View {
        let models = environment.document.recentModels
        if !models.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Recent models")
                    .font(.title3.weight(.semibold))
                ForEach(models) { file in
                    Button {
                        onImportModels([file.url])
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "cube")
                                .foregroundStyle(.secondary)
                            Text(file.url.lastPathComponent)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(file.date, format: .relative(presentation: .named))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Actions

    private func reloadRecents() {
        recentProjects = EnginePaths.recentProjects(limit: 12)
    }

    private static func modificationDate(of url: URL) -> Date? {
        do {
            return try url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
        } catch {
            // The card simply shows no date for a file that vanished or
            // cannot be read; opening it reports the real failure.
            return nil
        }
    }

    private func handleImport(_ result: Result<[URL], any Error>) {
        switch result {
        case .success(let urls):
            switch importMode {
            case .project:
                guard let url = urls.first else { return }
                onOpenProject(url)
            case .models:
                guard !urls.isEmpty else { return }
                onImportModels(urls)
            }
        case .failure(let error):
            environment.status.report(
                .document,
                failure: AppFailure.wrap(error, operation: "choose file from Home")
            )
        }
    }
}
