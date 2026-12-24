// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import OrcaPython
import os

/// What went wrong in a plugin, in the plugin's own words.
struct PluginError: Error, LocalizedError, Sendable {
    let type: String
    let message: String
    var errorDescription: String? { message }
}

/// The Python interpreter plugins run in (Sources/OrcaPython). It starts
/// with the first plugin and stays: CPython cannot be restarted in a process.
///
/// Calls run on threads of their own, never on the main thread: plugin code
/// may wait for the user, whose answer needs the main thread.
enum PluginRuntime {
    typealias Handler = @MainActor @Sendable (_ plugin: String, _ method: String, _ json: String) async -> String

    /// Answers the plugins' calls; set once, before `start`.
    private static let handler = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    /// Grants the guard can read without waiting for the main thread:
    /// plugin -> kind -> targets.
    private static let grants = OSAllocatedUnfairLock<[String: [String: Set<String>]]>(initialState: [:])

    static func setHandler(_ handler: @escaping Handler) {
        self.handler.withLock { $0 = handler }
    }

    static func setGrants(_ granted: [String: Set<String>], for plugin: String) {
        grants.withLock { $0[plugin] = granted }
    }

    /// The Python framework is in the app (Distribution/install-python.sh).
    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: libraryURL.path)
            && FileManager.default.fileExists(atPath: homeURL.path)
    }

    private static var libraryURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Frameworks/Python.framework/Python")
    }

    private static var homeURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("python", isDirectory: true)
    }

    /// Starts the interpreter; a second call does nothing.
    static func start(plugins: URL) async throws {
        let manager = FileManager.default
        let cache = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("python", isDirectory: true)
        let temporary = manager.temporaryDirectory.appendingPathComponent("plugins", isDirectory: true)
        for directory in [cache, temporary, plugins] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let modules = EnginePaths.bundledResourcesDirectory.appendingPathComponent("Plugins", isDirectory: true)
        let paths = [libraryURL, homeURL, modules, plugins, cache, temporary].map(\.path)
        let failure = await onOwnThread { () -> String? in
            let texts = paths.map { strdup($0) }
            defer { texts.forEach { free($0) } }
            var raw = opy_paths(
                library: texts[0], home: texts[1], modules: texts[2],
                plugins: texts[3], cache: texts[4], temporary: texts[5])
            guard let message = opy_start(&raw, pluginHostCallback) else { return nil }
            defer { free(message) }
            return String(cString: message)
        }
        if let failure { throw PluginError(type: "RuntimeError", message: failure) }
    }

    /// Calls `function` of orcapad_host.py. Returns the JSON of its result.
    static func call<Value: Decodable & Sendable>(
        _ function: String, _ arguments: [String: any Sendable] = [:], as type: Value.Type
    ) async throws -> Value {
        let json = try encode(arguments)
        let text = await onOwnThread { () -> String in
            guard let answer = opy_call("", function, json) else { return "" }
            defer { free(answer) }
            return String(cString: answer)
        }
        let data = Data(text.utf8)
        let failure = try JSONDecoder().decode(Failure.self, from: data)
        if let message = failure.error {
            throw PluginError(type: failure.type ?? "", message: message)
        }
        if let nothing = PluginNothing() as? Value { return nothing }
        return try JSONDecoder().decode(Success<Value>.self, from: data).ok
    }

    private struct Failure: Decodable { let type: String?; let error: String? }
    private struct Success<Value: Decodable>: Decodable { let ok: Value }

    static func encode(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
        return String(decoding: data, as: UTF8.self)
    }

    /// Python code wants a deeper stack than a dispatch worker has.
    private static func onOwnThread<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            let thread = Thread { continuation.resume(returning: work()) }
            thread.stackSize = 8 << 20
            thread.name = "OrcaPad plugin call"
            thread.start()
        }
    }

    /// Runs on a Python thread that holds no lock, so it may wait.
    fileprivate static func answer(plugin: String, method: String, json: String) -> String {
        if method == "permission.check", let known = checkGranted(plugin: plugin, json: json) {
            return known ? #"{"ok":true}"# : #"{"ok":false}"#
        }
        guard let handler = handler.withLock({ $0 }) else {
            return #"{"error":"OrcaPad is not ready"}"#
        }
        let reply = Reply()
        Task { @MainActor in
            reply.finish(await handler(plugin, method, json))
        }
        return reply.wait()
    }

    /// Nil when the user has to be asked.
    private static func checkGranted(plugin: String, json: String) -> Bool? {
        struct Request: Decodable { let kind: String; let target: String }
        do {
            let request = try JSONDecoder().decode(Request.self, from: Data(json.utf8))
            let granted = grants.withLock { $0[plugin]?[request.kind] } ?? []
            if granted.contains(request.target) || granted.contains("*") { return true }
            // Threads are declared when the plugin loads, not asked for later.
            return request.kind == "network" || request.kind == "listen" ? nil : false
        } catch {
            return false
        }
    }

    private final class Reply: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private var text = ""
        func finish(_ text: String) { self.text = text; semaphore.signal() }
        func wait() -> String { semaphore.wait(); return text }
    }
}

private func pluginHostCallback(
    _ plugin: UnsafePointer<CChar>?, _ method: UnsafePointer<CChar>?, _ json: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    guard let plugin, let method, let json else { return nil }
    return strdup(PluginRuntime.answer(
        plugin: String(cString: plugin), method: String(cString: method), json: String(cString: json)))
}
