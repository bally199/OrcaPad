// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI
import UniformTypeIdentifiers

/// Desktop's Plugins dialog: install, switch on and off, run, configure.
struct PluginsSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var askingForLink = false
    @State private var link = ""
    @State private var isInstalling = false
    @State private var failure: String?
    @State private var path: [String] = []

    private var store: PluginStore { environment.plugins }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if !store.isAvailable {
                    Section {
                        Label("This build has no Python, so plugins cannot run.", systemImage: "exclamationmark.triangle")
                    }
                }
                Section {
                    ForEach(store.installed) { plugin in
                        NavigationLink(value: plugin.key) { PluginRow(plugin: plugin) }
                    }
                    if store.installed.isEmpty {
                        Text("No plugins yet. Install a plugin file (.py) made for OrcaSlicer 2.5 or later.")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Plugins run on this device and only reach the addresses you allow. Those that change slicing or add printer connections do not run in OrcaPad.")
                }
                Section {
                    Button { importing = true } label: {
                        Label("Install from file…", systemImage: "square.and.arrow.down")
                    }
                    Button { askingForLink = true } label: {
                        Label("Install from link…", systemImage: "link")
                    }
                    if isInstalling { ProgressView() }
                    if let failure {
                        Text(failure).foregroundStyle(.red).accessibilityIdentifier("plugins.failure")
                    }
                }
                .disabled(isInstalling)
            }
            .navigationTitle("Plugins")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(for: String.self) { PluginDetailView(key: $0) }
            .fileImporter(
                isPresented: $importing,
                allowedContentTypes: [UTType(filenameExtension: "py") ?? .plainText, .pythonScript]
            ) { result in
                switch result {
                case .success(let url): Task { await install(file: url) }
                case .failure(let error): failure = error.localizedDescription
                }
            }
            .alert("Install from link", isPresented: $askingForLink) {
                TextField("https://github.com/…", text: $link)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("Install") { Task { await install(link: link) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The address of a plugin file, or of a GitHub project whose latest release has one.")
            }
        }
    }

    private func install(file url: URL) async {
        await install(name: url.lastPathComponent) {
            let secured = url.startAccessingSecurityScopedResource()
            defer { if secured { url.stopAccessingSecurityScopedResource() } }
            return (url.lastPathComponent, try Data(contentsOf: url))
        }
    }

    private func install(link text: String) async {
        await install(name: text) {
            let url = try await PluginDownload.resolve(text)
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw PluginError(type: "", message: "The server answered \(http.statusCode) for \(url.absoluteString).")
            }
            return (url.lastPathComponent, data)
        }
    }

    private func install(name: String, _ read: () async throws -> (String, Data)) async {
        failure = nil
        isInstalling = true
        defer { isInstalling = false }
        do {
            let (fileName, data) = try await read()
            path = [try await store.install(source: data, fileName: fileName)]
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// Finds the plugin file behind a link.
enum PluginDownload {
    static func resolve(_ text: String) async throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed.contains("://") ? trimmed : "https://" + trimmed),
              url.scheme == "https", let host = url.host() else {
            throw PluginError(type: "", message: "Enter an https address.")
        }
        let parts = url.path.split(separator: "/").map(String.init)
        guard host == "github.com" || host == "www.github.com", parts.count >= 2 else { return url }
        if parts.count > 4, parts[2] == "blob" {
            // A file on GitHub: the page shows it, the raw address is it.
            return raw(parts[0], parts[1], path: parts[3...].joined(separator: "/"))
        }
        if url.pathExtension == "py" { return url }
        struct Release: Decodable {
            struct Asset: Decodable { let name: String; let browser_download_url: URL }
            let assets: [Asset]
        }
        guard let api = URL(string: "https://api.github.com/repos/\(parts[0])/\(parts[1])/releases/latest") else {
            throw PluginError(type: "", message: "This is not a GitHub project address.")
        }
        let (data, response) = try await URLSession.shared.data(from: api)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw PluginError(type: "", message: "This GitHub project has no release to install from.")
        }
        let files = try JSONDecoder().decode(Release.self, from: data).assets.filter { $0.name.hasSuffix(".py") }
        guard files.count == 1 else {
            throw PluginError(type: "", message: files.isEmpty
                ? "The latest release of this project has no plugin file (.py)."
                : "The latest release has several .py files. Use the address of the one you want.")
        }
        return files[0].browser_download_url
    }

    private static func raw(_ owner: String, _ project: String, path: String) -> URL {
        URL(string: "https://raw.githubusercontent.com")!.appendingPathComponent("\(owner)/\(project)/\(path)")
    }
}

private struct PluginRow: View {
    let plugin: InstalledPlugin
    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "puzzlepiece.extension").foregroundStyle(DesktopTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(plugin.name)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Toggle("Enabled", isOn: Binding(
                get: { plugin.isEnabled },
                set: { on in Task { await environment.plugins.setEnabled(plugin.key, on) } }
            ))
            .labelsHidden()
        }
    }

    private var status: String {
        switch environment.plugins.phases[plugin.key] ?? .off {
        case .off: return "Off · \(plugin.version)"
        case .starting: return "Starting…"
        case .running: return "Running · \(plugin.version)"
        case .failed(let message): return message
        }
    }
}

private struct PluginDetailView: View {
    let key: String
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingRemoval = false

    private var store: PluginStore { environment.plugins }

    var body: some View {
        if let plugin = store.installed.first(where: { $0.key == key }) {
            List {
                Section {
                    if !plugin.summary.isEmpty { Text(plugin.summary) }
                    LabeledContent("Version", value: plugin.version)
                    if !plugin.author.isEmpty { LabeledContent("Author", value: plugin.author) }
                    Toggle("Enabled", isOn: Binding(
                        get: { plugin.isEnabled },
                        set: { on in Task { await store.setEnabled(key, on) } }
                    ))
                    if case .failed(let message) = store.phases[key] {
                        Text(message).foregroundStyle(.red).textSelection(.enabled)
                        Button("Try again") { Task { await store.restart(key) } }
                    } else if store.phases[key] == .starting {
                        ProgressView()
                    }
                }
                ForEach(store.capabilities(of: key)) { capability in
                    Section(capability.name) {
                        if !capability.supported {
                            Text("This part (\(capability.type)) does not run in OrcaPad.").foregroundStyle(.secondary)
                        }
                        if capability.isScript {
                            Button {
                                Task { await store.run(key, capability: capability.name) }
                            } label: { Label("Run", systemImage: "play.fill") }
                                .accessibilityIdentifier("plugin.run")
                        }
                        NavigationLink {
                            PluginConfigView(key: key, capability: capability)
                        } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                    }
                }
                permissions(plugin)
                if let lines = store.logs[key], !lines.isEmpty {
                    Section {
                        NavigationLink("Log") { PluginLogView(lines: lines) }
                    }
                }
                Section {
                    Button("Remove plugin", role: .destructive) { confirmingRemoval = true }
                }
            }
            .navigationTitle(plugin.name)
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("Remove \(plugin.name)?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    Task {
                        await store.remove(key)
                        dismiss()
                    }
                }
            } message: {
                Text("Its settings and everything it saved, such as a print history, are deleted.")
            }
        }
    }

    @ViewBuilder
    private func permissions(_ plugin: InstalledPlugin) -> some View {
        let network = plugin.grants["network"] ?? []
        let listen = plugin.grants["listen"] ?? []
        if !network.isEmpty || !listen.isEmpty {
            Section("Allowed") {
                ForEach(network, id: \.self) { Text("Connect to \($0)") }
                    .onDelete { rows in
                        for row in rows { store.revoke(key, kind: "network", target: network[row]) }
                    }
                ForEach(listen, id: \.self) { Text("Accept connections on \($0)") }
                    .onDelete { rows in
                        for row in rows { store.revoke(key, kind: "listen", target: listen[row]) }
                    }
            }
        }
    }
}

private struct PluginLogView: View {
    let lines: [String]

    var body: some View {
        ScrollView {
            Text(lines.joined(separator: "\n"))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .defaultScrollAnchor(.bottom)
        .navigationTitle("Log")
        .toolbar { ShareLink(item: lines.joined(separator: "\n")) }
    }
}

/// A capability's settings: its own page, or its JSON (desktop's fallback).
private struct PluginConfigView: View {
    let key: String
    let capability: PluginCapability
    @Environment(AppEnvironment.self) private var environment
    @State private var web: PluginWebView?
    @State private var text = ""
    @State private var failure: String?

    private var store: PluginStore { environment.plugins }

    var body: some View {
        Group {
            if let web {
                WebHost(view: web)
            } else {
                Form {
                    Section {
                        TextEditor(text: $text)
                            .font(.callout.monospaced())
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .frame(minHeight: 260)
                    } footer: {
                        if let failure { Text(failure).foregroundStyle(.red) }
                    }
                    Button("Save") { save(text) }
                    Button("Restore defaults") { Task { await restore() } }
                }
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        text = store.config(key, capability: capability.name)
        guard capability.config_ui else { return }
        do {
            let html = try await store.configPage(key, capability: capability.name)
            guard !html.isEmpty else { return }
            let view = PluginWebView(purpose: .settings(config: text)) { kind, json in
                switch kind {
                case "save": save(json)
                case "restore": Task { await restore() }
                default: break
                }
            }
            view.show(html)
            web = view
        } catch {
            failure = error.localizedDescription
        }
    }

    private func save(_ json: String) {
        do {
            _ = try JSONDecoder().decode(PluginJSON.self, from: Data(json.utf8))
        } catch {
            failure = "This is not valid JSON."
            return
        }
        failure = nil
        text = json
        store.saveConfig(key, capability: capability.name, text: json)
        web?.post(json, function: "__orcaConfig")
    }

    private func restore() async {
        do {
            save(try await store.defaultConfig(key, capability: capability.name))
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// A plugin's message over the page (desktop: a notification in the 3D view).
struct PluginNoticeBanner: View {
    let notice: PluginNotice
    let store: PluginStore

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: notice.isWarning ? "exclamationmark.triangle.fill" : "puzzlepiece.extension.fill")
                .foregroundStyle(notice.isWarning ? Color.yellow : DesktopTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.plugin).font(.caption.weight(.semibold))
                Text(notice.text).font(.caption).foregroundStyle(.secondary).lineLimit(5)
                if !notice.actionTitle.isEmpty {
                    Button(notice.actionTitle) { store.act(on: notice) }.font(.caption.weight(.semibold))
                }
            }
            Spacer(minLength: 4)
            Button { store.dismissNotice(notice.id) } label: {
                Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(12)
        .frame(maxWidth: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityIdentifier("plugin.notice")
    }
}
