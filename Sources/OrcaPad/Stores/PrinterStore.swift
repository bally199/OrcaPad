// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import Observation
import OrcaBridge

/// Physical printers (desktop PhysicalPrinterCollection, engine-persisted)
/// and the Device tab's selection. Main-actor state owner: views borrow it,
/// engine calls cross the single `BackgroundWork` boundary.
@MainActor
@Observable
final class PrinterStore {
    typealias Record = EnginePresets.PhysicalPrinterRecord

    /// Why a printer's web interface cannot be shown (desktop
    /// PrintHost::get_print_host_webui yields no usable URL).
    enum WebUIError: LocalizedError, Equatable, Sendable {
        case noAddress(printer: String)
        case invalidURL(printer: String, value: String)

        var errorDescription: String? {
            switch self {
            case .noAddress(let printer):
                return "\(printer) has no host or device UI address."
            case .invalidURL(let printer, let value):
                return "\(printer): \"\(value)\" is not a valid web address."
            }
        }
    }

    private let status: StatusCenter
    private static let selectionKey = "device.selectedPrinter"

    private(set) var printers: [Record] = []
    private(set) var isLoaded = false
    private(set) var isSaving = false
    private(set) var selectedName: String?

    init(status: StatusCenter) {
        self.status = status
        selectedName = UserDefaults.standard.string(forKey: Self.selectionKey)
    }

    /// The printer the Device tab shows: the explicit choice when it still
    /// exists, else (desktop rule) the physical printer of the selected
    /// printer preset, else the first one.
    func selectedPrinter(machinePreset: String) -> Record? {
        if let selectedName, let chosen = printers.first(where: { $0.name == selectedName }) {
            return chosen
        }
        return printers.first { $0.presetNames.contains(machinePreset) } ?? printers.first
    }

    func select(_ name: String) {
        selectedName = name
        UserDefaults.standard.set(name, forKey: Self.selectionKey)
    }

    /// Desktop's Device page belongs to the selected printer preset: picking
    /// another preset shows its printer, so that a plate goes to the machine
    /// it was sliced for. A preset without a printer leaves the page alone.
    func follow(machinePreset: String) {
        let own = printers.filter { $0.presetNames.contains(machinePreset) }
        guard let first = own.first, !own.contains(where: { $0.name == selectedName }) else { return }
        select(first.name)
    }

    func reload(presets engine: EnginePresets) async {
        let result = await BackgroundWork.run(operation: "load physical printers") {
            try engine.physicalPrinters().get()
        }
        switch result {
        case .success(let records):
            printers = (records + bambuPrinters())
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            isLoaded = true
        case .failure(let failure):
            status.report(.device, failure: failure)
        }
    }

    private func bambuPrinters() -> [Record] {
        do {
            return try BambuLan.load()
        } catch {
            status.report(.device, failure: .wrap(error, operation: "read Bambu printers"))
            return []
        }
    }

    /// Bambu printers are not the engine's: stored beside them. False when
    /// that failed.
    private func changeBambu(_ operation: String, _ change: (inout [Record]) -> Void) -> Bool {
        do {
            var records = try BambuLan.load()
            change(&records)
            try BambuLan.save(records)
            return true
        } catch {
            status.report(.device, failure: .wrap(error, operation: operation))
            return false
        }
    }

    /// What a Bambu printer said when it was last asked.
    func setPhase(_ phase: PrinterPhase, for name: String) { phases[name] = phase }

    /// Stores a change made on the user's behalf (a plugin's): waits for its
    /// turn. A printer that is new is shown; for a known one the page stays
    /// where it is.
    @discardableResult
    func update(_ record: Record, presets engine: EnginePresets) async -> Bool {
        while isSaving {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return await save(record, presets: engine, selecting: selectedName == nil || !printers.contains { $0.name == record.name })
    }

    /// Creates or updates `record` (keyed by name). Returns whether the
    /// engine stored it.
    @discardableResult
    func save(_ record: Record, presets engine: EnginePresets, selecting: Bool = true) async -> Bool {
        guard !isSaving else {
            status.report(.device, "save printer blocked: another save is running")
            return false
        }
        if record.hostType == BambuLan.hostType {
            // Re-typing an engine printer as a Bambu one would leave both.
            if printers.contains(where: { $0.name == record.name && $0.hostType != record.hostType }) {
                await delete(record.name, presets: engine)
            }
            guard changeBambu("save printer", { records in
                records.removeAll { $0.name == record.name }
                records.append(record)
            }) else { return false }
            if selecting { select(record.name) }
            await reload(presets: engine)
            status.report(.device, "\(record.name): saved")
            return true
        }
        isSaving = true
        let result = await BackgroundWork.run(operation: "save physical printer") {
            try engine.upsertPhysicalPrinter(
                name: record.name,
                hostType: record.hostType,
                url: record.url,
                webUI: record.webUI,
                apiKey: record.apiKey,
                presetName: record.presetNames.first ?? ""
            ).get()
        }
        isSaving = false
        switch result {
        case .success:
            if selecting { select(record.name) }
            await reload(presets: engine)
            status.report(.device, "\(record.name): saved")
            return true
        case .failure(let failure):
            status.report(.device, failure: failure)
            return false
        }
    }

    func delete(_ name: String, presets engine: EnginePresets) async {
        guard !isSaving else {
            status.report(.device, "delete printer blocked: another save is running")
            return
        }
        if printers.contains(where: { $0.name == name && $0.hostType == BambuLan.hostType }) {
            if changeBambu("delete printer", { $0.removeAll { $0.name == name } }) {
                await reload(presets: engine)
                status.report(.device, "\(name): deleted")
            }
            return
        }
        isSaving = true
        let result = await BackgroundWork.run(operation: "delete physical printer") {
            try engine.deletePhysicalPrinter(name: name).get()
        }
        isSaving = false
        switch result {
        case .success:
            await reload(presets: engine)
            status.report(.device, "\(name): deleted")
        case .failure(let failure):
            status.report(.device, failure: failure)
        }
    }

    // MARK: Live status (desktop device list: every printer, not just the
    // selected one)

    enum PrinterPhase: Equatable, Sendable {
        case checking
        case online
        case offline
    }

    /// Per-printer reachability, keyed by name; probed from the Device tab.
    private(set) var phases: [String: PrinterPhase] = [:]
    private let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 6
        return URLSession(configuration: configuration)
    }()

    /// Probes EVERY printer's web UI concurrently (short-timeout HEAD;
    /// any HTTP answer — even 404 — proves the host is up).
    func refreshStatuses() async {
        guard !printers.isEmpty else { return }
        for printer in printers
        where phases[printer.name] != .online && printer.hostType != BambuLan.hostType {
            phases[printer.name] = .checking
        }
        await withTaskGroup(of: (String, Bool).self) { group in
            // A Bambu printer is asked by its own page (BambuPrinterView).
            for printer in printers where printer.hostType != BambuLan.hostType {
                guard case .success(let url) = Self.webUIURL(for: printer) else {
                    phases[printer.name] = .offline
                    continue
                }
                let request = Self.webUIRequest(for: printer, url: url)
                group.addTask { [probeSession] in
                    let reachable: Bool
                    do {
                        let (_, response) = try await probeSession.data(for: request)
                        reachable = (response as? HTTPURLResponse) != nil
                    } catch {
                        reachable = false
                    }
                    return (printer.name, reachable)
                }
            }
            for await (name, reachable) in group {
                phases[name] = reachable ? .online : .offline
            }
        }
    }

    /// Desktop `PrintHost::get_print_host_webui`: the device UI address when
    /// set, else the host address; a missing scheme means http.
    static func webUIURL(for printer: Record) -> Result<URL, WebUIError> {
        let webUI = printer.webUI.trimmingCharacters(in: .whitespaces)
        let host = printer.url.trimmingCharacters(in: .whitespaces)
        var address = webUI.isEmpty ? host : webUI
        guard !address.isEmpty else { return .failure(.noAddress(printer: printer.name)) }
        let lowered = address.lowercased()
        if !lowered.hasPrefix("http") && !lowered.hasPrefix("file:") {
            address = "http://" + address
        }
        guard let url = URL(string: address), url.host() != nil else {
            return .failure(.invalidURL(printer: printer.name, value: address))
        }
        return .success(url)
    }

    /// Desktop MainFrame::load_printer_url passes the API key only for
    /// PrusaLink / Prusa Connect.
    static func webUIRequest(for printer: Record, url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        if ["prusalink", "prusaconnect"].contains(printer.hostType), !printer.apiKey.isEmpty {
            request.setValue(printer.apiKey, forHTTPHeaderField: "X-Api-Key")
        }
        return request
    }
}

extension EnginePresets.PhysicalPrinterRecord {
    func with(webUI: String) -> Self {
        Self(name: name, hostType: hostType, url: url, webUI: webUI, apiKey: apiKey, presetNames: presetNames)
    }
}
