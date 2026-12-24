// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import Observation
import OrcaBridge

/// Desktop's "Step file import parameters" question, asked before a STEP
/// file is read; the answers are remembered as its defaults.
@MainActor
@Observable
final class StepImport {
    struct Options: Equatable, Sendable {
        var linearDeflection = 0.003
        var angleDeflection = 0.5
        var splitsCompounds = false
    }

    struct Request: Identifiable {
        let id = UUID()
        let fileName: String
    }

    static let askKey = "step.import.ask"
    private static let linearKey = "step.import.linear"
    private static let angleKey = "step.import.angle"
    private static let splitKey = "step.import.split"

    private(set) var request: Request?
    private var waiting: CheckedContinuation<Options?, Never>?

    var remembered: Options {
        let store = UserDefaults.standard
        var options = Options()
        if let linear = store.object(forKey: Self.linearKey) as? Double, (0.001...0.1).contains(linear) {
            options.linearDeflection = linear
        }
        if let angle = store.object(forKey: Self.angleKey) as? Double, (0.01...1).contains(angle) {
            options.angleDeflection = angle
        }
        options.splitsCompounds = store.bool(forKey: Self.splitKey)
        return options
    }

    /// Settles how `file` is read. False when the user cancelled; true at
    /// once for files that are not STEP.
    func prepare(for file: URL) async throws -> Bool {
        guard ModelFileTypes.isStep(file) else { return true }
        var options = remembered
        if UserDefaults.standard.object(forKey: Self.askKey) as? Bool ?? true {
            guard waiting == nil else { return false }
            let answer = await withCheckedContinuation { continuation in
                waiting = continuation
                request = Request(fileName: file.lastPathComponent)
            }
            guard let answer else { return false }
            options = answer
        }
        try EngineRuntime.setStepImport(
            linearDeflection: options.linearDeflection,
            angleDeflection: options.angleDeflection,
            splitCompounds: options.splitsCompounds).get()
        return true
    }

    /// The sheet's answer; nil cancels the import.
    func answer(_ options: Options?, asksAgain: Bool = true) {
        if let options {
            let store = UserDefaults.standard
            store.set(options.linearDeflection, forKey: Self.linearKey)
            store.set(options.angleDeflection, forKey: Self.angleKey)
            store.set(options.splitsCompounds, forKey: Self.splitKey)
            store.set(asksAgain, forKey: Self.askKey)
        }
        request = nil
        let continuation = waiting
        waiting = nil
        continuation?.resume(returning: options)
    }
}
