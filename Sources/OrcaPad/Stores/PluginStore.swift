// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import Observation
import OrcaBridge
import os

/// An installed plugin with everything OrcaPad remembers about it.
struct InstalledPlugin: Codable, Identifiable, Equatable, Sendable {
    struct Config: Codable, Equatable, Sendable {
        var text: String
        var version: String
    }

    /// Folder and file name; also how the plugin is addressed.
    let key: String
    var name: String
    var version: String
    var author: String
    var summary: String
    var isEnabled = true
    /// What the user allowed: "network" and "listen" addresses, "threads".
    var grants: [String: [String]] = [:]
    /// Settings by capability name (the plugin's own JSON).
    var configs: [String: Config] = [:]

    var id: String { key }
}

struct PluginCapability: Decodable, Identifiable, Equatable, Sendable {
    let name: String
    let type: String
    let supported: Bool
    let config_ui: Bool

    var id: String { name }
    var isPage: Bool { supported && type == "Pages" }
    var isScript: Bool { supported && type == "Script" }
}

/// A page a plugin adds to the top bar.
struct PluginPage: Identifiable, Equatable, Hashable, Sendable {
    let plugin: String
    let capability: String
    var id: String { "\(plugin)/\(capability)" }
}

struct PluginNotice: Identifiable, Equatable, Sendable {
    let id: Int
    let plugin: String
    let text: String
    let isWarning: Bool
    let actionTitle: String
    let action: Int
}

/// Installed plugins, what they may do, and the application's side of their
/// calls (desktop PluginManager, PluginLoader and the orca.host functions).
@MainActor
@Observable
final class PluginStore {
    enum Phase: Equatable {
        case off
        case starting
        case running([PluginCapability])
        case failed(String)
    }

    private(set) var installed: [InstalledPlugin] = []
    private(set) var phases: [String: Phase] = [:]
    private(set) var logs: [String: [String]] = [:]
    private(set) var notice: PluginNotice?
    /// Counts starts: pages served by a plugin reload when it changes.
    private(set) var generation = 0
    /// Plugins of the last session are still starting.
    private(set) var isStarting = false

    /// The application the plugins see; set by AppEnvironment.
    @ObservationIgnored weak var environment: AppEnvironment?
    /// Messages for an open plugin page, by page id.
    @ObservationIgnored var pageSenders: [String: (String) -> Void] = [:]

    private let status: StatusCenter
    private let logger = Logger(subsystem: "ie.duz.OrcaPad", category: "plugins")
    private var noticeSerial = 0
    private var windows: [Int: PluginWindowController] = [:]
    /// Python is loaded the first time a plugin starts.
    private var runtime: Task<Void, any Error>?

    init(status: StatusCenter) {
        self.status = status
    }

    // MARK: Files

    private static let root = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("orcapad-plugins", isDirectory: true)
    private static let folder = root.appendingPathComponent("installed", isDirectory: true)
    private static let index = root.appendingPathComponent("plugins.json")

    private static func directory(of key: String) -> URL {
        folder.appendingPathComponent(key, isDirectory: true)
    }

    private static func script(of key: String) -> URL {
        directory(of: key).appendingPathComponent(key + ".py")
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(installed).write(to: Self.index, options: .atomic)
        } catch {
            status.report(.plugins, failure: .wrap(error, operation: "save the plugin list"))
        }
    }

    private func update(_ key: String, _ change: (inout InstalledPlugin) -> Void) {
        guard let index = installed.firstIndex(where: { $0.key == key }) else { return }
        change(&installed[index])
        save()
        publishGrants(installed[index])
    }

    private func publishGrants(_ plugin: InstalledPlugin) {
        PluginRuntime.setGrants(plugin.grants.mapValues(Set.init), for: plugin.key)
    }

    // MARK: Life cycle

    var isAvailable: Bool { PluginRuntime.isAvailable }

    var pages: [PluginPage] {
        installed.flatMap { plugin in
            capabilities(of: plugin.key).filter(\.isPage).map {
                PluginPage(plugin: plugin.key, capability: $0.name)
            }
        }
    }

    func capabilities(of key: String) -> [PluginCapability] {
        if case .running(let capabilities) = phases[key] { return capabilities }
        return []
    }

    /// Reads the installed plugins and starts the enabled ones.
    func startEnabled() async {
        guard installed.isEmpty, FileManager.default.fileExists(atPath: Self.index.path) else { return }
        do {
            installed = try JSONDecoder().decode([InstalledPlugin].self, from: Data(contentsOf: Self.index))
        } catch {
            status.report(.plugins, failure: .wrap(error, operation: "read the plugin list"))
            return
        }
        isStarting = true
        defer { isStarting = false }
        for plugin in installed where plugin.isEnabled {
            await start(plugin.key)
        }
    }

    /// The app's own use of the interpreter (bambu_lan.py).
    func callHost<Value: Decodable & Sendable>(
        _ function: String, _ values: [String: any Sendable], as type: Value.Type
    ) async throws -> Value {
        guard isAvailable else {
            throw PluginError(type: "", message: "This build of OrcaPad has no Python, which this needs.")
        }
        try await startRuntime()
        return try await PluginRuntime.call(function, values, as: type)
    }

    private func startRuntime() async throws {
        if let runtime { return try await runtime.value }
        PluginRuntime.setHandler { [weak self] plugin, method, json in
            guard let self else { return #"{"error":"OrcaPad is closing"}"# }
            return await self.answer(plugin: plugin, method: method, json: json)
        }
        let task = Task { try await PluginRuntime.start(plugins: Self.folder) }
        runtime = task
        try await task.value
    }

    func start(_ key: String) async {
        guard let plugin = installed.first(where: { $0.key == key }) else { return }
        phases[key] = .starting
        publishGrants(plugin)
        do {
            guard isAvailable else {
                throw PluginError(type: "", message: "This build of OrcaPad has no Python, so it cannot run plugins.")
            }
            try await startRuntime()
            let capabilities = try await PluginRuntime.call(
                "load", ["key": key, "path": Self.script(of: key).path], as: [PluginCapability].self)
            phases[key] = .running(capabilities)
            generation += 1
            status.report(.plugins, "\(plugin.name): running")
        } catch {
            phases[key] = .failed(error.localizedDescription)
            status.report(.plugins, failure: .unexpected(
                operation: plugin.name, diagnostic: error.localizedDescription))
        }
    }

    private func stop(_ key: String) async {
        guard case .running = phases[key] else {
            phases[key] = .off
            return
        }
        do {
            _ = try await PluginRuntime.call("unload", ["key": key], as: PluginNothing.self)
        } catch {
            status.report(.plugins, failure: .wrap(error, operation: "stop plugin"))
        }
        phases[key] = .off
        generation += 1
    }

    func setEnabled(_ key: String, _ enabled: Bool) async {
        update(key) { $0.isEnabled = enabled }
        if enabled {
            await start(key)
        } else {
            await stop(key)
            await releaseDevicePages()
        }
    }

    func restart(_ key: String) async {
        await stop(key)
        await start(key)
    }

    /// Installs a single-file plugin, or updates it: settings and permissions
    /// stay, as on desktop. Returns its key.
    func install(source: Data, fileName: String) async throws -> String {
        let manifest = try PluginManifest(source: source)
        let stem = (fileName as NSString).deletingPathExtension
        let key = String(stem.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" }.prefix(80))
        guard !key.isEmpty, key.contains(where: \.isLetter) else { throw PluginManifest.ReadError.notAPlugin }
        await stop(key)
        try FileManager.default.createDirectory(at: Self.directory(of: key), withIntermediateDirectories: true)
        try source.write(to: Self.script(of: key), options: .atomic)
        if !installed.contains(where: { $0.key == key }) {
            installed.append(InstalledPlugin(
                key: key, name: manifest.name, version: manifest.version,
                author: manifest.author, summary: manifest.description))
        }
        update(key) {
            $0.name = manifest.name
            $0.version = manifest.version
            $0.author = manifest.author
            $0.summary = manifest.description
            $0.isEnabled = true
        }
        await start(key)
        return key
    }

    func remove(_ key: String) async {
        await stop(key)
        await releaseDevicePages()
        installed.removeAll { $0.key == key }
        phases[key] = nil
        logs[key] = nil
        save()
        do {
            try FileManager.default.removeItem(at: Self.directory(of: key))
        } catch {
            status.report(.plugins, failure: .wrap(error, operation: "remove plugin files"))
        }
    }

    func revoke(_ key: String, kind: String, target: String) {
        update(key) { $0.grants[kind]?.removeAll { $0 == target } }
    }

    /// Back in the foreground: iOS may have taken the plugins' sockets.
    func resume() async {
        guard phases.values.contains(where: { if case .running = $0 { true } else { false } }) else { return }
        do {
            for key in try await PluginRuntime.call("dead_listeners", as: [String].self) {
                logger.notice("restarting \(key, privacy: .public): its server did not survive the background")
                await restart(key)
            }
        } catch {
            status.report(.plugins, failure: .wrap(error, operation: "check plugins"))
        }
    }

    /// A plugin that is gone no longer serves its page: printers go back to
    /// their own web interface.
    private func releaseDevicePages() async {
        guard let environment, let engine = environment.presets.engineForSlicing else { return }
        for record in environment.printers.printers {
            guard let page = URL(string: record.webUI), Self.isLoopback(page), !record.url.isEmpty else { continue }
            await environment.printers.update(record.with(webUI: ""), presets: engine)
        }
    }

    static func isLoopback(_ url: URL) -> Bool {
        ["127.0.0.1", "localhost", "::1"].contains(url.host() ?? "")
    }

    // MARK: Using plugins

    /// Desktop "Run": executes a script capability and shows its message.
    func run(_ key: String, capability: String) async {
        struct Outcome: Decodable, Sendable { let status: String; let message: String }
        do {
            let outcome = try await PluginRuntime.call(
                "execute", ["key": key, "capability": capability], as: Outcome.self)
            guard !outcome.message.isEmpty else { return }
            show(outcome.message, plugin: key, warning: outcome.status.hasSuffix("Error"))
        } catch {
            show(error.localizedDescription, plugin: key, warning: true)
        }
    }

    func page(_ page: PluginPage) async throws -> String {
        struct Page: Decodable, Sendable { let html: String }
        return try await PluginRuntime.call(
            "page", ["key": page.plugin, "capability": page.capability], as: Page.self).html
    }

    func send(_ json: String, to page: PluginPage) {
        forward("page_message", ["key": page.plugin, "capability": page.capability], data: json)
    }

    func configPage(_ key: String, capability: String) async throws -> String {
        try await PluginRuntime.call("config_ui", ["key": key, "capability": capability], as: String.self)
    }

    func defaultConfig(_ key: String, capability: String) async throws -> String {
        try await PluginRuntime.call("default_config", ["key": key, "capability": capability], as: String.self)
    }

    func config(_ key: String, capability: String) -> String {
        installed.first { $0.key == key }?.configs[capability]?.text ?? "{}"
    }

    func saveConfig(_ key: String, capability: String, text: String) {
        update(key) { $0.configs[capability] = .init(text: text, version: $0.version) }
    }

    /// Tells the plugins what happened (desktop fire_lifecycle_event).
    func notify(_ event: String, name: String = "", failed: Bool = false, message: String = "") {
        guard generation > 0 else { return }
        Task {
            do {
                let context: [String: any Sendable] = ["name": name, "code": failed ? 1 : 0, "msg": message]
                _ = try await PluginRuntime.call(
                    "lifecycle", ["event": event, "context": context], as: PluginNothing.self)
            } catch {
                logger.error("\(event, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Notices

    private func show(_ text: String, plugin: String, warning: Bool, actionTitle: String = "", action: Int = 0) {
        noticeSerial += 1
        let shown = PluginNotice(
            id: noticeSerial, plugin: name(of: plugin), text: text, isWarning: warning,
            actionTitle: actionTitle, action: action)
        notice = shown
        guard !warning else { return }
        Task {
            do { try await Task.sleep(for: .seconds(actionTitle.isEmpty ? 6 : 15)) } catch { return }
            dismissNotice(shown.id)
        }
    }

    func dismissNotice(_ id: Int) {
        if notice?.id == id { notice = nil }
    }

    func act(on notice: PluginNotice) {
        dismissNotice(notice.id)
        Task {
            do {
                _ = try await PluginRuntime.call(
                    "notification_action", ["id": notice.action], as: PluginNothing.self)
            } catch {
                show(error.localizedDescription, plugin: notice.plugin, warning: true)
            }
        }
    }

    private func name(of key: String) -> String {
        installed.first { $0.key == key }?.name ?? key
    }

    // MARK: Windows

    private func forward(_ function: String, _ arguments: [String: any Sendable], data: String) {
        Task {
            do {
                var arguments = arguments
                arguments["data"] = try JSONDecoder().decode(PluginJSON.self, from: Data(data.utf8)).value
                _ = try await PluginRuntime.call(function, arguments, as: PluginNothing.self)
            } catch {
                logger.error("\(function, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func windowMessage(_ id: Int, event: String, json: String = "null") {
        if event == "close" { windows[id] = nil }
        forward("window_event", ["id": id, "event": event], data: json)
    }

    // MARK: The plugins' calls

    private struct Request: Decodable {
        struct Permissions: Decodable { }
        var text: String?
        var title: String?
        var buttons: String?
        var html: String?
        var id: Int?
        var width: Double?
        var height: Double?
        var data: PluginJSON?
        var level: Int?
        var action_title: String?
        var action: Int?
        var plugin: String?
        var capability: String?
        var config: String?
        var kind: String?
        var target: String?
        var network: [String]?
        var threads: Bool?
        var type: String?
        var state: String?
        var values: [String: String]?
    }

    private func answer(plugin: String, method: String, json: String) async -> String {
        do {
            let request = try JSONDecoder().decode(Request.self, from: Data(json.utf8))
            let value = try await perform(method, request, plugin: plugin)
            return "{\"ok\":" + (try PluginRuntime.encode(value)) + "}"
        } catch {
            let failure = error as? PluginError
            do {
                return try PluginRuntime.encode([
                    "type": failure?.type ?? "RuntimeError", "error": error.localizedDescription
                ])
            } catch {
                return #"{"error":"OrcaPad could not answer"}"#
            }
        }
    }

    private func perform(_ method: String, _ request: Request, plugin: String) async throws -> Any {
        switch method {
        case "log":
            let line = request.text ?? ""
            logs[plugin, default: []].append(line)
            if logs[plugin]!.count > 400 { logs[plugin]!.removeFirst(100) }
            logger.notice("[\(plugin, privacy: .public)] \(line, privacy: .public)")
            return true
        case "plugin.storage":
            return Self.directory(of: plugin).path
        case "app.info":
            let language = Locale.preferredLanguages.first ?? "en"
            return [
                "version": Self.orcaVersion, "build": "OrcaPad", "mode": "editor",
                "language": language.replacingOccurrences(of: "-", with: "_"), "stealth_mode": false,
                "is_signed_in": environment?.cloud.isSignedIn ?? false, "is_bambu_signed_in": false
            ] as [String: Any]
        case "config.get":
            let stored = installed.first { $0.key == request.plugin }?.configs[request.capability ?? ""]
            return ["config": stored?.text ?? "{}", "version": stored?.version ?? ""]
        case "config.save":
            saveConfig(request.plugin ?? "", capability: request.capability ?? "", text: request.config ?? "{}")
            return true
        case "permission.request":
            return await requestPermissions(request)
        case "permission.check":
            return await ask(kind: request.kind ?? "", target: request.target ?? "", plugin: plugin)
        case "preset.read":
            return try presetRecord(type: request.type ?? "", edited: request.state == "edited")
        case "preset.names":
            return try (environment?.presets.names(for: presetKind(request.type ?? "")) ?? []).map(\.name)
        case "preset.filament_slots":
            return environment?.presets.filamentSlots.map(\.presetName) ?? []
        case "preset.commit":
            return try await commit(request)
        case "ui.notify":
            show(request.text ?? "", plugin: plugin, warning: (request.level ?? 3) >= 7,
                 actionTitle: (request.action ?? 0) > 0 ? (request.action_title ?? "") : "",
                 action: request.action ?? 0)
            return true
        case "ui.message":
            return await PluginDialogs.message(
                title: request.title ?? "", text: request.text ?? "", buttons: request.buttons ?? "ok")
        case "window.open":
            guard let id = request.id else { return false }
            let window = PluginWindowController(
                id: id, title: request.title ?? "", html: request.html ?? "", store: self,
                size: CGSize(width: request.width ?? 820, height: request.height ?? 600))
            windows[id] = window
            try await PluginDialogs.present(window)
            return true
        case "window.post":
            windows[request.id ?? 0]?.post(try (request.data?.text() ?? "null"))
            return true
        case "window.close":
            windows.removeValue(forKey: request.id ?? 0)?.closeFromPlugin()
            return true
        case "page.post":
            pageSenders["\(request.plugin ?? "")/\(request.capability ?? "")"]?(try (request.data?.text() ?? "null"))
            return true
        default:
            throw PluginError(type: "RuntimeError", message: "\(method) is not available in OrcaPad")
        }
    }

    /// The engine version plugins check their compatibility against.
    static var orcaVersion: String {
        ProfileUpdates.engineVersion
    }

    // MARK: Permissions

    /// What a plugin declares while it loads: one question for all of it.
    private func requestPermissions(_ request: Request) async -> Bool {
        let key = request.plugin ?? ""
        let known = installed.first { $0.key == key }?.grants ?? [:]
        let addresses = (request.network ?? []).filter {
            !$0.hasPrefix("127.") && $0 != "localhost" && !(known["network"] ?? []).contains($0)
        }
        let wantsThreads = request.threads == true && known["threads"] == nil
        guard wantsThreads || !addresses.isEmpty else { return true }
        var wishes: [String] = []
        if wantsThreads { wishes.append("work in the background while OrcaPad is open") }
        if !addresses.isEmpty { wishes.append("connect to " + addresses.joined(separator: ", ")) }
        let allowed = await PluginDialogs.ask(
            title: "Allow “\(name(of: key))”?",
            text: "This plugin wants to " + wishes.joined(separator: " and to ")
                + ". Only use plugins from people you trust.",
            accept: "Allow", refuse: "Don’t Allow")
        guard allowed else { return false }
        update(key) {
            if wantsThreads { $0.grants["threads"] = [""] }
            $0.grants["network", default: []] += addresses
        }
        return true
    }

    /// Questions already on screen: a plugin's threads may ask the same thing
    /// at the same time, and "no" stands until the plugin starts again.
    private var asked: [String: Task<Bool, Never>] = [:]

    private func ask(kind: String, target: String, plugin: String) async -> Bool {
        let question = "\(generation) \(plugin) \(kind) \(target)"
        if let task = asked[question] { return await task.value }
        let text = kind == "listen"
            ? "The plugin wants to accept connections from other devices on your network (\(target))."
            : "The plugin wants to connect to \(target)."
        let title = "Allow “\(name(of: plugin))”?"
        let task = Task {
            await PluginDialogs.ask(title: title, text: text, accept: "Allow", refuse: "Don’t Allow")
        }
        asked[question] = task
        let allowed = await task.value
        if allowed {
            update(plugin) {
                if !($0.grants[kind] ?? []).contains(target) { $0.grants[kind, default: []].append(target) }
            }
            asked[question] = nil
        }
        return allowed
    }

    // MARK: Presets

    private func presetKind(_ type: String) throws -> PresetKind {
        switch type {
        case "Printer": return .machine
        case "Filament": return .filament
        case "Print": return .process
        default: throw PluginError(type: "ValueError", message: "no presets of type \(type)")
        }
    }

    /// The settings OrcaPad keeps with a printer on the Device page, where
    /// desktop keeps them in the printer preset.
    private static let deviceKeys = ["host_type", "print_host", "print_host_webui", "printhost_apikey"]

    /// The Device page's printer and whether the selected printer preset is
    /// the one it belongs to.
    private var deviceRecord: (record: PrinterStore.Record, matchesPreset: Bool)? {
        guard let environment else { return nil }
        let machine = environment.presets.selection.machine
        let own = environment.printers.printers.filter { $0.presetNames.contains(machine) }
        if let selected = environment.printers.selectedPrinter(machinePreset: machine) {
            if own.contains(where: { $0.name == selected.name }) { return (selected, true) }
            // The page of a plugin's printer stays that plugin's while another
            // printer preset is in use. Any other printer is not this preset's.
            if environment.printers.selectedName != nil, !own.isEmpty || Self.hasPluginPage(selected) {
                return (selected, false)
            }
        }
        return own.first.map { ($0, true) }
    }

    private static func hasPluginPage(_ record: PrinterStore.Record) -> Bool {
        URL(string: record.webUI).map(isLoopback) ?? false
    }

    private func presetRecord(type: String, edited: Bool) throws -> [String: Any] {
        guard let environment, environment.presets.isReady else {
            throw PluginError(type: "RuntimeError", message: "the presets are not loaded yet")
        }
        let presets = environment.presets
        let kind = try presetKind(type)
        var values = (edited ? presets.editedConfigs[kind] : presets.systemConfigs[kind]) ?? [:]
        var name = presets.selectedName(for: kind)
        if kind == .machine, let device = deviceRecord {
            if !device.matchesPreset {
                values = [:]
                name = device.record.presetNames.first ?? device.record.name
            }
            values["host_type"] = device.record.hostType
            values["print_host"] = device.record.url
            values["print_host_webui"] = device.record.webUI
            values["printhost_apikey"] = device.record.apiKey
        }
        return [
            "type": type, "name": name, "values": values,
            "dirty": edited && !presets.modifiedKeys(in: kind).isEmpty
        ]
    }

    private func commit(_ request: Request) async throws -> Bool {
        guard let environment, let engine = environment.presets.engineForSlicing else {
            throw PluginError(type: "RuntimeError", message: "the presets are not loaded yet")
        }
        let presets = environment.presets
        let kind = try presetKind(request.type ?? "")
        let current = try presetRecord(type: request.type ?? "", edited: true)
        guard current["name"] as? String == request.target else {
            throw PluginError(type: "RuntimeError", message: "the selected preset changed")
        }
        var values = request.values ?? [:]
        if kind == .machine {
            var device: [String: String] = [:]
            for key in Self.deviceKeys { device[key] = values.removeValue(forKey: key) }
            if !device.isEmpty {
                let known = current["values"] as? [String: String] ?? [:]
                let model = known["printer_model"] ?? presets.selection.machine
                let isTaken = environment.printers.printers.contains { $0.name == model }
                let base = deviceRecord?.record ?? PrinterStore.Record(
                    name: isTaken ? presets.selection.machine : model,
                    hostType: known["host_type"] ?? "octoprint", url: "", webUI: "", apiKey: "",
                    presetNames: [presets.selection.machine])
                var address = device["print_host"] ?? base.url
                if !address.isEmpty, !address.contains("://") { address = "http://" + address }
                let updated = PrinterStore.Record(
                    name: base.name, hostType: device["host_type"] ?? base.hostType, url: address,
                    webUI: device["print_host_webui"] ?? base.webUI,
                    apiKey: device["printhost_apikey"] ?? base.apiKey, presetNames: base.presetNames)
                guard await environment.printers.update(updated, presets: engine) else {
                    throw PluginError(type: "ValueError", message: "the printer could not be saved")
                }
            }
        }
        for (key, value) in values.sorted(by: { $0.key < $1.key }) {
            guard presets.definesKey(key, kind: kind) else {
                throw PluginError(type: "ValueError", message: "\(key) is not a setting of this preset")
            }
            presets.queueValue(kind: kind, key: key, serializedValue: value)
        }
        await presets.settleEdits()
        return !presets.modifiedKeys(in: kind).isEmpty
    }
}

/// Any answer will do.
struct PluginNothing: Decodable, Sendable {
    init() {}
    init(from decoder: any Decoder) throws {}
}

/// A JSON value on its way between a web page and a plugin.
struct PluginJSON: Codable, Sendable {
    let value: any Sendable

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = NSNull()
        } else if let flag = Self.attempt({ try container.decode(Bool.self) }) {
            value = flag
        } else if let whole = Self.attempt({ try container.decode(Int.self) }) {
            value = whole
        } else if let number = Self.attempt({ try container.decode(Double.self) }) {
            value = number
        } else if let text = Self.attempt({ try container.decode(String.self) }) {
            value = text
        } else if let list = Self.attempt({ try container.decode([PluginJSON].self) }) {
            value = list.map(\.value)
        } else {
            value = try container.decode([String: PluginJSON].self).mapValues(\.value)
        }
    }

    func encode(to encoder: any Encoder) throws {
        throw EncodingError.invalidValue(value, .init(codingPath: [], debugDescription: "use text()"))
    }

    func text() throws -> String { try PluginRuntime.encode(value) }

    /// A value of another type is not a failure here, only not a match.
    private static func attempt<Value>(_ body: () throws -> Value) -> Value? {
        do { return try body() } catch { return nil }
    }
}
