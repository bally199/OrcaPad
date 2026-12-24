// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation

/// The tests of desktop's Calibration menu, in its order.
enum CalibrationTest: String, CaseIterable, Identifiable, Sendable {
    case temperature
    case maxFlowrate
    case pressureAdvance
    case flowRatio
    case retraction
    case cornering
    case shapingFrequency
    case shapingDamping
    case vfa

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .temperature: "Temperature"
        case .maxFlowrate: "Max flowrate"
        case .pressureAdvance: "Pressure advance"
        case .flowRatio: "Flow ratio"
        case .retraction: "Retraction"
        case .cornering: "Cornering"
        case .shapingFrequency: "Input Shaping Frequency"
        case .shapingDamping: "Input Shaping Damping/zeta factor"
        case .vfa: "VFA"
        }
    }

    var dialogTitle: String {
        switch self {
        case .temperature: "Temperature calibration"
        case .maxFlowrate: "Max volumetric speed test"
        case .pressureAdvance: "PA Calibration"
        case .flowRatio: "Flow Ratio Calibration"
        case .retraction: "Retraction"
        case .cornering: "Cornering test"
        case .shapingFrequency: "Input shaping Frequency test"
        case .shapingDamping: "Input shaping Damp test"
        case .vfa: "VFA test"
        }
    }

    /// The page desktop's Wiki Guide button opens.
    var guide: URL? {
        let page = switch self {
        case .temperature: "temp_calib"
        case .maxFlowrate: "volumetric_speed_calib"
        case .pressureAdvance: "pressure_advance_calib"
        case .flowRatio: "flow_ratio_calib"
        case .retraction: "retraction_calib"
        case .cornering: "cornering_calib"
        case .shapingFrequency, .shapingDamping: "input_shaping_calib"
        case .vfa: "vfa_calib"
        }
        return URL(string: "https://www.orcaslicer.com/wiki/\(page)")
    }

    static let overview = URL(string: "https://www.orcaslicer.com/wiki/calibration_guide")
}

/// What a dialog hands to the engine (`orca_plater_run_calibration`).
struct CalibrationParameters: Encodable, Equatable, Sendable {
    var test: String
    var start: Double?
    var end: Double?
    var step: Double?
    var numbers: Bool?
    var accelerations: [Double]?
    var speeds: [Double]?
    var frequencyX: [Double]?
    var frequencyY: [Double]?
    var shaper: String?
    var model: Int?
    var layerHeight: Double?
    var resize: Bool?
    var linear: Bool?
    var pass: Int?
    var monotonic: Bool?

    enum CodingKeys: String, CodingKey {
        case test, start, end, step, numbers, accelerations, speeds
        case frequencyX = "frequency_x"
        case frequencyY = "frequency_y"
        case shaper, model
        case layerHeight = "layer_height"
        case resize, linear, pass, monotonic
    }

    func json() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

/// A typed number, with either decimal separator.
enum CalibrationNumber {
    static func parse(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    /// Desktop's comma-separated lists; empty text is no value at all.
    static func parseList(_ text: String) -> [Double]? {
        var values: [Double] = []
        for part in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace }) {
            guard let value = Double(part), value.isFinite, value > 0 else { return nil }
            values.append(value)
        }
        return values
    }
}
