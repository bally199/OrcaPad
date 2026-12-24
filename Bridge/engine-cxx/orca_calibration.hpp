// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors
//
// Calibration tests (desktop menu Calibration), used by orca_bridge.cpp.
#pragma once

#include "libslic3r/Model.hpp"
#include "libslic3r/PresetBundle.hpp"
#include "libslic3r/calib.hpp"

#include <optional>
#include <string>
#include <vector>

namespace orcapad {

struct FlowTest {
    bool linear    = true; // "YOLO"
    int  pass      = 1;
    bool monotonic = false; // else Archimedean chords
};

struct CalibrationResult {
    // Goes to Print::set_calib_params on every slice of this document; the
    // flow test has none.
    std::optional<Slic3r::Calib_Params> params;
    std::vector<std::string>            notes;
};

// What the calibration dialogs need to know about the edited presets.
bool                     is_belt_printer(const Slic3r::PresetBundle &bundle);
Slic3r::GCodeFlavor      gcode_flavor(const Slic3r::PresetBundle &bundle);
bool                     uses_junction_deviation(const Slic3r::PresetBundle &bundle);
std::vector<std::string> input_shaper_names(const Slic3r::PresetBundle &bundle);

struct LayerSpeedLimit {
    double layer_height = 0.;
    double speed        = 0.;
};
// How fast an outer wall may go under the filament's volumetric limit.
struct WallSpeedLimits {
    double                       max_volumetric_speed = 0.; // 0: no limit, the rest is empty
    LayerSpeedLimit              resized;                   // test model scaled to the nozzle
    LayerSpeedLimit              preset;                    // model as it is
    std::vector<LayerSpeedLimit> profiles;                  // the printer's own layer heights
};
WallSpeedLimits wall_speed_limits(const Slic3r::PresetBundle &bundle);

// What desktop's dialog would say about these values; empty when fine.
std::string calibration_problem(const Slic3r::Calib_Params &params, const FlowTest &flow,
                                const Slic3r::PresetBundle &bundle);

// Puts the test model on the empty `model` and changes the edited presets the
// way desktop does. Throws Slic3r::RuntimeError with a message for the user.
CalibrationResult run_calibration(Slic3r::Model &model, Slic3r::PresetBundle &bundle,
                                  const Slic3r::Calib_Params &params, const FlowTest &flow,
                                  const Slic3r::Vec3d &plate_origin, const Slic3r::Vec2d &plate_centre);

// The pressure advance pattern is drawn by custom G-code made from the final
// settings, so it is added to the plate's model right before slicing.
void add_pressure_advance_gcode(Slic3r::Model &plate_model, const Slic3r::Calib_Params &params,
                                const Slic3r::DynamicPrintConfig &config, bool is_bbl_machine,
                                const Slic3r::Vec3d &plate_origin, int plate_index);

} // namespace orcapad
