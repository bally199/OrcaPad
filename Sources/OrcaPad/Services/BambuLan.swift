// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import OrcaBridge
import Security

/// Bambu Lab printers on the local network: the printer's own LAN mode with
/// the access code from its screen (Resources/Plugins/bambu_lan.py does the
/// talking). Bambu's cloud is not involved.
enum BambuLan {
    /// Stands beside the engine's host types in the Device page's printer
    /// list; such records are kept here, not by the engine.
    static let hostType = "bambulan"

    struct Tray: Decodable, Equatable, Identifiable, Sendable {
        let slot: Int
        let label: String
        let type: String
        let colour: String
        let name: String

        var id: Int { slot }
        static let externalSlot = 254
        var title: String { "\(label) · \(name.isEmpty ? type : name)" }
    }

    struct Status: Decodable, Equatable, Sendable {
        let serial: String
        let model: String
        let state: String
        let job: String
        let percent: Int
        let minutesLeft: Int
        let layer: Int
        let layers: Int
        let nozzle: Double
        let nozzleTarget: Double
        let bed: Double
        let bedTarget: Double
        let chamber: Double
        let error: Int
        let hasAMS: Bool
        let trays: [Tray]
        let external: Tray?

        enum CodingKeys: String, CodingKey {
            case serial, model, state, job, percent, layer, layers, nozzle, bed, chamber, error, trays, external
            case minutesLeft = "minutes_left"
            case nozzleTarget = "nozzle_target"
            case bedTarget = "bed_target"
            case hasAMS = "has_ams"
        }

        var isPrinting: Bool { ["RUNNING", "PAUSE", "PREPARE", "SLICING"].contains(state) }

        var stateText: String {
            switch state {
            case "IDLE": "Idle"
            case "PREPARE": "Preparing"
            case "RUNNING": "Printing"
            case "PAUSE": "Paused"
            case "FINISH": "Finished"
            case "FAILED": "Stopped"
            case "SLICING": "Slicing"
            default: state.capitalized
            }
        }
    }

    enum Command: String, Sendable { case pause, resume, stop }

    struct Progress: Decodable, Equatable, Sendable {
        let sent: Int
        let size: Int
        let step: String
    }

    struct Sent: Decodable, Equatable, Sendable {
        let file: String
        let started: Bool
    }

    struct PrintOptions: Equatable, Sendable {
        var starts = true
        var levelsBed = true
        var calibratesFlow = false
        var recordsTimelapse = false
    }

    // MARK: Stored printers

    private struct Stored: Codable {
        let name: String
        let address: String
        let serial: String
        let accessCode: String
        let presets: [String]
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ie.duz.OrcaPad.bambu-lan",
            kSecAttrAccount as String: "printers",
        ]
    }

    /// Kept in the Keychain, because an access code opens the printer.
    static func load() throws -> [EnginePresets.PhysicalPrinterRecord] {
        guard let data = try read() else { return [] }
        return try JSONDecoder().decode([Stored].self, from: data).map {
            EnginePresets.PhysicalPrinterRecord(
                name: $0.name, hostType: hostType, url: $0.address, webUI: $0.serial,
                apiKey: $0.accessCode, presetNames: $0.presets)
        }
    }

    static func save(_ records: [EnginePresets.PhysicalPrinterRecord]) throws {
        try write(JSONEncoder().encode(records.map {
            Stored(
                name: $0.name, address: $0.url, serial: $0.webUI, accessCode: $0.apiKey,
                presets: $0.presetNames)
        }))
    }

    #if targetEnvironment(simulator)
    // The unsigned test build has no Keychain (errSecMissingEntitlement).
    private static let simulatorKey = "bambu-lan.printers"

    private static func read() throws -> Data? {
        UserDefaults.standard.data(forKey: simulatorKey)
    }

    private static func write(_ data: Data) throws {
        UserDefaults.standard.set(data, forKey: simulatorKey)
    }
    #else
    private static func read() throws -> Data? {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw AppFailure.invariant(
                operation: "read Bambu printers", diagnostic: "Keychain status \(status)")
        }
        return data
    }

    private static func write(_ data: Data) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw AppFailure.invariant(
                operation: "save Bambu printers", diagnostic: "Keychain status \(status)")
        }
    }
    #endif
}

/// An answer of bambu_lan.py: the value, or a message for the user.
private struct BambuAnswer<Value: Decodable & Sendable>: Decodable, Sendable {
    let value: Value?
    let problem: String?

    private enum CodingKeys: CodingKey { case problem }

    init(from decoder: any Decoder) throws {
        var text: String?
        do {
            text = try decoder.container(keyedBy: CodingKeys.self)
                .decodeIfPresent(String.self, forKey: .problem)
        } catch DecodingError.typeMismatch {
            text = nil  // the value is not an object, so it is no problem
        }
        problem = text
        value = text == nil ? try Value(from: decoder) : nil
    }
}

struct BambuProblem: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension PluginStore {
    private func bambu<Value: Decodable & Sendable>(
        _ action: String, _ values: [String: any Sendable], as type: Value.Type
    ) async throws -> Value {
        let answer = try await callHost(
            "bambu", values.merging(["action": action]) { old, _ in old }, as: BambuAnswer<Value>.self)
        if let problem = answer.problem { throw BambuProblem(message: problem) }
        guard let value = answer.value else { throw BambuProblem(message: "The printer gave no answer.") }
        return value
    }

    private func address(of printer: PrinterStore.Record) -> [String: any Sendable] {
        ["host": printer.url, "code": printer.apiKey, "serial": printer.webUI]
    }

    func bambuStatus(_ printer: PrinterStore.Record) async throws -> BambuLan.Status {
        try await bambu("status", address(of: printer), as: BambuLan.Status.self)
    }

    func bambuCommand(_ command: BambuLan.Command, _ printer: PrinterStore.Record) async throws {
        _ = try await bambu(
            "command", address(of: printer).merging(["name": command.rawValue]) { old, _ in old },
            as: Bool.self)
    }

    /// Uploads a sliced 3MF and, when asked, prints `plate` (1-based).
    /// `trays` says where each of the project's filaments comes from.
    func bambuSend(
        _ file: URL, name: String, plate: Int, trays: [Int], options: BambuLan.PrintOptions,
        job: String, to printer: PrinterStore.Record
    ) async throws -> BambuLan.Sent {
        let external = trays.allSatisfy { $0 < 0 || $0 == BambuLan.Tray.externalSlot }
        let values: [String: any Sendable] = [
            "job": job, "path": file.path, "name": name, "start": options.starts, "plate": plate,
            "trays": trays, "use_ams": !external, "bed_levelling": options.levelsBed,
            "flow_calibration": options.calibratesFlow, "timelapse": options.recordsTimelapse,
        ]
        return try await bambu(
            "send", address(of: printer).merging(values) { _, new in new }, as: BambuLan.Sent.self)
    }

    func bambuProgress(_ job: String) async throws -> BambuLan.Progress {
        try await bambu("progress", ["job": job], as: BambuLan.Progress.self)
    }

    func bambuCancel(_ job: String) async throws {
        _ = try await bambu("cancel", ["job": job], as: Bool.self)
    }
}
