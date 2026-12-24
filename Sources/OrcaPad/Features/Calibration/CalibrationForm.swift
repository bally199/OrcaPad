// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import OrcaBridge

/// The values of a calibration dialog. The defaults and the reasoning about
/// speeds are desktop's (calib_dlg.cpp); whether numbers make sense is
/// checked by the Bridge with desktop's rules.
struct CalibrationForm: Equatable, Sendable {
    enum Method: String, CaseIterable, Identifiable, Sendable {
        case tower = "PA Tower"
        case line = "PA Line"
        case pattern = "PA Pattern"
        var id: String { rawValue }
    }

    enum Filament: String, CaseIterable, Identifiable, Sendable {
        case pla = "PLA"
        case abs = "ABS/ASA"
        case petg = "PETG"
        case pctg = "PCTG"
        case tpu = "TPU"
        case paCF = "PA-CF"
        case petCF = "PET-CF"
        case custom = "Custom"
        var id: String { rawValue }

        var range: (start: Int, end: Int) {
            switch self {
            case .pla, .custom: (230, 190)
            case .abs: (270, 230)
            case .petg: (250, 230)
            case .pctg: (280, 240)
            case .tpu: (240, 210)
            case .paCF, .petCF: (320, 280)
            }
        }
    }

    enum FlowTest: String, CaseIterable, Identifiable, Sendable {
        case coarse = "Pass 1 (Coarse)"
        case fine = "Pass 2 (Fine)"
        case recommended = "YOLO (Recommended)"
        case perfectionist = "YOLO (Perfectionist)"
        var id: String { rawValue }
    }

    var start = ""
    var end = ""
    var step = ""
    var filament = Filament.pla
    var isBowden = false
    var method = Method.tower
    var numbers = false
    var accelerations = ""
    var speeds = ""
    var flowTest = FlowTest.recommended
    var isMonotonic = false
    var model = 0
    var shaper = ""
    var xStart = ""
    var xEnd = ""
    var yStart = ""
    var yEnd = ""
    var isResized = true
    var adjustsToFlow = true

    init() {}

    init(test: CalibrationTest, info: EnginePresets.CalibrationInfo) {
        shaper = info.shapers.first ?? ""
        switch test {
        case .temperature:
            setFilamentRange()
            step = "5"
        case .maxFlowrate:
            (start, end, step) = ("5", "20", "0.5")
        case .pressureAdvance:
            start = "0"
            setAdvanceRange()
        case .retraction:
            (start, end, step) = ("0", "2", "0.1")
        case .vfa:
            (start, end, step) = ("40", "200", "10")
        case .cornering:
            (start, end) = info.usesJunctionDeviation ? ("0", "0.25") : ("1", "15")
        case .shapingFrequency:
            start = "0.15"
            (xStart, xEnd, yStart, yEnd) = ("15", "110", "15", "110")
        case .shapingDamping:
            (start, end) = ("0", "0.4")
            (xStart, yStart) = ("30", "30")
        case .flowRatio:
            break
        }
    }

    mutating func setFilamentRange() {
        start = String(filament.range.start)
        end = String(filament.range.end)
    }

    /// PA_Calibration_Dlg::reset_params
    mutating func setAdvanceRange() {
        start = "0"
        numbers = method != .tower
        end = isBowden ? "1" : method == .pattern ? "0.08" : "0.1"
        step = switch (isBowden, method) {
        case (true, .pattern): "0.05"
        case (true, _): "0.02"
        case (false, .pattern): "0.005"
        case (false, _): "0.002"
        }
    }

    struct Refusal: Error, Equatable {
        let message: String
    }

    struct Ready: Equatable {
        var parameters: CalibrationParameters
        /// Something desktop asks about before it goes on.
        var warning: String?
    }

    func parameters(
        for test: CalibrationTest, info: EnginePresets.CalibrationInfo
    ) -> Result<Ready, Refusal> {
        do {
            return .success(try read(test, info: info))
        } catch let refusal as Refusal {
            return .failure(refusal)
        } catch {
            return .failure(Refusal(message: error.localizedDescription))
        }
    }

    private func number(_ text: String, _ name: String) throws -> Double {
        guard let value = CalibrationNumber.parse(text) else {
            throw Refusal(message: "\(name): please enter a number.")
        }
        return value
    }

    private func list(_ text: String, _ name: String) throws -> [Double] {
        guard let values = CalibrationNumber.parseList(text) else {
            throw Refusal(message: "\(name): please enter numbers separated by commas.")
        }
        return values
    }

    private func read(_ test: CalibrationTest, info: EnginePresets.CalibrationInfo) throws -> Ready {
        var result = CalibrationParameters(test: "")
        switch test {
        case .temperature:
            result.test = "temperature"
            // Desktop rounds down to its steps of 5 °C.
            result.start = (try number(start, "Start temp") / 5).rounded(.down) * 5
            result.end = (try number(end, "End temp") / 5).rounded(.down) * 5
            result.step = 5
            result.resize = isResized
        case .maxFlowrate:
            result.test = "volumetric_speed"
            try readRange(into: &result)
        case .retraction:
            result.test = "retraction"
            try readRange(into: &result)
        case .pressureAdvance:
            result.test = switch method {
            case .tower: "pa_tower"
            case .line: "pa_line"
            case .pattern: "pa_pattern"
            }
            try readRange(into: &result)
            result.numbers = numbers
            if method == .pattern {
                result.accelerations = try list(accelerations, "Accelerations")
                result.speeds = try list(speeds, "Speeds")
            }
        case .flowRatio:
            result.test = "flow"
            result.linear = flowTest == .recommended || flowTest == .perfectionist
            result.pass = flowTest == .coarse || flowTest == .recommended ? 1 : 2
            result.monotonic = isMonotonic
        case .cornering:
            result.test = "cornering"
            result.start = try number(start, "Start")
            let end = try number(end, "End")
            result.end = end
            result.model = model
            let risky = info.usesJunctionDeviation ? 0.25 : 20.0
            if end > risky {
                return Ready(
                    parameters: result,
                    warning: "NOTE: High values may cause Layer shift (>\(risky.formatted()))")
            }
        case .shapingFrequency:
            result.test = "shaping_frequency"
            result.start = try number(start, "Damp")
            let x = [try number(xStart, "Start frequency"), try number(xEnd, "End frequency")]
            result.frequencyX = x
            // RepRapFirmware uses the same frequency range for both axes.
            result.frequencyY = info.flavor == "reprap"
                ? x : [try number(yStart, "Y start"), try number(yEnd, "Y end")]
            result.shaper = shaper
            result.model = model
        case .shapingDamping:
            result.test = "shaping_damping"
            result.start = try number(start, "Damp start")
            result.end = try number(end, "Damp end")
            let x = try number(xStart, "Frequency")
            let y = info.flavor == "reprap" ? x : try number(yStart, "Y frequency")
            result.frequencyX = [x, x]
            result.frequencyY = [y, y]
            result.shaper = shaper
            result.model = model
        case .vfa:
            result.test = "vfa"
            try readRange(into: &result)
            result.resize = isResized
            result.layerHeight = 0
            return try fitToVolumetricLimit(result, info: info)
        }
        return Ready(parameters: result)
    }

    private func readRange(into result: inout CalibrationParameters) throws {
        result.start = try number(start, "Start")
        result.end = try number(end, "End")
        result.step = try number(step, "Step")
    }

    /// VFA_Test_Dlg::on_start: a tower whose end speed the filament cannot
    /// reach prints its upper blocks all at the same speed.
    private func fitToVolumetricLimit(
        _ wanted: CalibrationParameters, info: EnginePresets.CalibrationInfo
    ) throws -> Ready {
        var result = wanted
        guard let limit = isResized ? info.resized : info.preset,
              let volumetric = info.maxVolumetricSpeed,
              let start = wanted.start, let end = wanted.end, let step = wanted.step,
              step > 0, end > limit.speed
        else { return Ready(parameters: result) }
        let endText = "\(end.formatted(.number.precision(.fractionLength(0)))) mm/s"
        let volumetricText = "\(volumetric.formatted(.number.precision(.fractionLength(1)))) mm³/s"
        func height(_ value: Double) -> String {
            "\(value.formatted(.number.precision(.fractionLength(2)))) mm"
        }
        let profiles = info.profiles ?? []
        guard isResized, adjustsToFlow, let lowest = profiles.first else {
            let advice = isResized
                ? (adjustsToFlow ? "" : " Enable “Auto-adjust” to fix this automatically, or continue anyway.")
                : " Enable “Auto-scale for nozzle” and “Auto-adjust” to fix this automatically, or continue anyway."
            return Ready(
                parameters: result,
                warning: "The end speed (\(endText)) exceeds the filament's maximum volumetric speed (\(volumetricText)), which limits the outer wall to about \(limit.speed.formatted(.number.precision(.fractionLength(0)))) mm/s at this line width and layer height. The upper blocks of the tower will not print at the requested speed.\(advice)")
        }
        // The thickest of the printer's own layer heights that reaches it.
        if let chosen = profiles.last(where: { $0.layerHeight <= limit.layerHeight + 1e-6 && $0.speed >= end }) {
            result.layerHeight = chosen.layerHeight
            return Ready(
                parameters: result,
                warning: "The end speed (\(endText)) exceeds the filament's maximum volumetric speed (\(volumetricText)) at the default layer height (\(height(limit.layerHeight))). The layer height is reduced to \(height(chosen.layerHeight)), a value used by this printer's profiles, so the tower can reach the requested speed.")
        }
        let reachable = max((lowest.speed / step).rounded(.down) * step, start + step)
        result.end = reachable
        result.layerHeight = lowest.layerHeight
        return Ready(
            parameters: result,
            warning: "Even at the smallest layer height used by this printer's profiles (\(height(lowest.layerHeight))) the end speed (\(endText)) exceeds the filament's maximum volumetric speed (\(volumetricText)). The layer height is set to \(height(lowest.layerHeight)) and the end speed lowered to \(reachable.formatted(.number.precision(.fractionLength(0)))) mm/s.")
    }
}
