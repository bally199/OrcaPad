// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors
//
// OrcaSlicer's calibration tests without its GUI. The functions below are
// those of src/slic3r/GUI/Plater.cpp and src/slic3r/Utils/CalibUtils.cpp
// (v2.5.4, GNU AGPL-3.0, see THIRD_PARTY.md) with only these changes:
//   - the preset bundle, the model and the plate are passed in;
//   - window updates are gone (the client reloads presets and scene);
//   - notifications are collected in m_notes;
//   - belt printers are refused, their branches left out;
//   - the pressure advance pattern stays on one plate.
// Compare with upstream when the engine pin moves.
#include "orca_calibration.hpp"

#include "libslic3r/Arrange.hpp"
#include "libslic3r/CutUtils.hpp"
#include "libslic3r/Exception.hpp"
#include "libslic3r/Flow.hpp"
#include "libslic3r/ModelArrange.hpp"
#include "libslic3r/ParameterUtils.hpp"
#include "libslic3r/Print.hpp"
#include "libslic3r/TriangleMesh.hpp"
#include "libslic3r/Utils.hpp"

#include <algorithm>
#include <boost/filesystem.hpp>
#include <boost/log/trivial.hpp>

#include <clocale>
#include <cmath>

using namespace Slic3r;

namespace orcapad {
namespace {

template <typename T, typename OptionType>
static void set_config_values(DynamicPrintConfig *config, const std::string &key, T value)
{
    auto config_opt = config->option<OptionType>(key);
    if (config_opt) {
        for (size_t i = 0; i < config_opt->values.size(); ++i) {
            config_opt->values[i] = value;
        }
    }
    else {
        BOOST_LOG_TRIVIAL(info) << "set_config_values: the key" << key << "is empty.";
    }
}

// Orca: a calibration print sets pressure advance explicitly to 0 on each extruder variant that
// has it disabled, so the value stored in the printer does not skew the result. Variants with
// pressure advance enabled keep their own value.
static void zero_pressure_advance_where_disabled(DynamicPrintConfig *filament_config)
{
    auto enable_pa   = filament_config->option<ConfigOptionBools>("enable_pressure_advance");
    auto pa          = filament_config->option<ConfigOptionFloats>("pressure_advance");
    auto adaptive_pa = filament_config->option<ConfigOptionBools>("adaptive_pressure_advance");
    if (!enable_pa || !pa || !adaptive_pa || pa->empty() || adaptive_pa->empty())
        return;
    // All variant keys share the variant count; widen a short one rather than index past it.
    if (pa->size() < enable_pa->size())
        pa->resize(enable_pa->size());
    if (adaptive_pa->size() < enable_pa->size())
        adaptive_pa->resize(enable_pa->size());
    for (size_t variant = 0; variant < enable_pa->size(); ++variant) {
        if (enable_pa->get_at(variant))
            continue;
        enable_pa->values[variant]   = true;
        pa->values[variant]          = 0.0;
        adaptive_pa->values[variant] = false;
    }
}

// Check if the machine supports Junction Deviation (Marlin firmware with machine_max_junction_deviation > 0)
static bool has_junction_deviation(const DynamicPrintConfig* printer_config)
{
    if (!printer_config) {
        return false;
    }
    const auto gcode_flavor = printer_config->option<ConfigOptionEnum<GCodeFlavor>>("gcode_flavor");
    const auto junction_dev = printer_config->option<ConfigOptionFloats>("machine_max_junction_deviation");
    return gcode_flavor &&
           gcode_flavor->value == GCodeFlavor::gcfMarlinFirmware &&
           junction_dev &&
           !junction_dev->values.empty() &&
           junction_dev->values.front() > 0.0;
}

static std::vector<InputShaperType> input_shaper_types_for_flavor(GCodeFlavor flavor)
{
    switch (flavor) {
    case GCodeFlavor::gcfKlipper:
        return {
            InputShaperType::Default,
            InputShaperType::ZV,
            InputShaperType::MZV,
            InputShaperType::ZVD,
            InputShaperType::EI,
            InputShaperType::TwoHumpEI,
            InputShaperType::ThreeHumpEI,
            InputShaperType::Disable
        };
    case GCodeFlavor::gcfRepRapFirmware:
        return {
            InputShaperType::Default,
            InputShaperType::MZV,
            InputShaperType::ZVD,
            InputShaperType::ZVDD,
            InputShaperType::ZVDDD,
            InputShaperType::EI2,
            InputShaperType::EI3,
            InputShaperType::DAA,
            InputShaperType::Disable
        };
    case GCodeFlavor::gcfMarlinFirmware:
        return {
            InputShaperType::ZV,
            InputShaperType::Disable
        };
    default:
        return {
            InputShaperType::Default,
            InputShaperType::Disable
        };
    }
}

class Runner {
public:
    Runner(Model &model, PresetBundle &bundle, const Vec3d &plate_origin, const Vec2d &plate_centre)
        : m_model(model), m_bundle(&bundle), m_plate_origin(plate_origin), m_plate_centre(plate_centre) {}

    Model &model() { return m_model; }
    std::optional<Calib_Params> m_params;
    std::vector<std::string>    m_notes;

private:
    Model        &m_model;
    PresetBundle *m_bundle;
    Vec3d         m_plate_origin;
    Vec2d         m_plate_centre;

    void m_done(const Calib_Params &params) { m_params = params; }

    // Rotating and scaling turn around the middle of a mesh, so it sits at the
    // origin; the instances keep their place in the world.
    static void centre_mesh(ModelObject &object)
    {
        const Vec3d shift = -object.raw_mesh_bounding_box().center();
        object.center_around_origin();
        for (ModelInstance *instance : object.instances)
            instance->set_offset(instance->get_offset() - instance->get_matrix().linear() * shift);
        object.invalidate_bounding_box();
    }

    // Plater::add_model for a bundled test model: on the bed, centred.
    bool add_model(bool, const std::string &path)
    {
        Model loaded = Model::read_from_file(path, nullptr, nullptr,
                                             LoadStrategy::AddDefaultInstances | LoadStrategy::LoadModel);
        if (loaded.objects.empty())
            throw Slic3r::RuntimeError("the test model is empty: " + path);
        BoundingBoxf3 all;
        for (ModelObject *object : loaded.objects) {
            centre_mesh(*object);
            all.merge(object->bounding_box_exact());
        }
        const Vec3d shift(m_plate_centre.x() - all.center().x(), m_plate_centre.y() - all.center().y(), 0.);
        for (ModelObject *object : loaded.objects) {
            object->translate_instances(shift);
            object->ensure_on_bed();
            m_model.add_object(*object);
        }
        return true;
    }

    // Plater::cut_horizontal and the part of apply_cut_object_to_model that
    // changes the model.
    void cut_horizontal(size_t obj_idx, size_t instance_idx, double z, ModelObjectCutAttributes attributes)
    {
        ModelObject *object          = m_model.objects.at(obj_idx);
        const Vec3d  instance_offset = object->instances.at(instance_idx)->get_offset();
        Cut          cut(object, static_cast<int>(instance_idx),
                         Geometry::translation_transform(z * Vec3d::UnitZ() - instance_offset), attributes);
        const auto   new_objects = cut.perform_with_plane();
        if (new_objects.empty())
            throw Slic3r::RuntimeError("cutting the test model left nothing");
        // The copies are made before the original (and `cut`, which owns
        // them) goes; the parts take its place at the front.
        m_model.delete_object(obj_idx);
        for (const ModelObject *part : new_objects)
            m_model.add_object(*part);
        for (ModelObject *part : m_model.objects) {
            centre_mesh(*part);
            part->ensure_on_bed();
        }
    }

    // The scale gizmo on everything at once.
    void scale_all(const Vec3d &factor)
    {
        BoundingBoxf3 all;
        for (const ModelObject *object : m_model.objects)
            all.merge(object->bounding_box_exact());
        for (ModelObject *object : m_model.objects) {
            for (ModelInstance *instance : object->instances) {
                instance->set_scaling_factor(instance->get_scaling_factor().cwiseProduct(factor));
                const Vec3d from = instance->get_offset() - all.center();
                Vec3d       to   = all.center() + from.cwiseProduct(factor);
                to.z()           = instance->get_offset(Z);
                instance->set_offset(to);
            }
            object->invalidate_bounding_box();
        }
    }

    ModelObject *add_cube()
    {
        ModelObject *object = m_model.add_object();
        object->name        = "Cube";
        TriangleMesh mesh(its_make_cube(20., 20., 20.));
        mesh.translate(-10.f, -10.f, 0.f);
        ModelVolume *volume = object->add_volume(std::move(mesh));
        volume->name        = "Cube";
        object->add_instance()->set_offset(Vec3d(m_plate_centre.x(), m_plate_centre.y(), 0.));
        object->ensure_on_bed();
        return object;
    }

public:
    void update_speed_parameter( const std::string& key)
    {
        auto preset_bundle   = m_bundle;
        auto& printer_config  = preset_bundle->printers.get_edited_preset().config;
        auto& filament_config = preset_bundle->filaments.get_edited_preset().config;
        auto& print_config    = preset_bundle->prints.get_edited_preset().config;

        int extruder_nums = preset_bundle->get_printer_extruder_count();
        std::vector<int> extruder_types      = printer_config.option<ConfigOptionEnumsGeneric>("extruder_type")->values;
        std::vector<int> nozzle_volume_types = preset_bundle->project_config.option<ConfigOptionEnumsGeneric>("nozzle_volume_type")->values;

        float nozzle_diameter = printer_config.option<ConfigOptionFloats>("nozzle_diameter")->values[0];
        float layer_height = print_config.option<ConfigOptionFloat>("layer_height")->value;
        float line_width = print_config.get_abs_value("line_width", nozzle_diameter);
        if (line_width <= 0.) line_width = Flow::auto_extrusion_width(frPerimeter, nozzle_diameter);

        Flow flow = Flow(line_width, layer_height, nozzle_diameter);

        for (size_t i = 0; i < extruder_nums; ++i) {
            int index = get_index_for_extruder_parameter(filament_config, "filament_max_volumetric_speed", i, ExtruderType(extruder_types[i]), NozzleVolumeType(nozzle_volume_types[i]));
            double filament_max_volumetric_speed = filament_config.option<ConfigOptionFloats>("filament_max_volumetric_speed")->get_at(index);
            double max_speed = filament_max_volumetric_speed / flow.mm3_per_mm();

            index = get_index_for_extruder_parameter(print_config, key, i, ExtruderType(extruder_types[i]), NozzleVolumeType(nozzle_volume_types[i]));
            ConfigOptionFloatsNullable *speed_opt = print_config.option<ConfigOptionFloatsNullable>(key);
            speed_opt->values[index] = max_speed;
        }
    }

    std::vector<double> generate_max_speed_parameter_value(const std::string &key, const float line_width, const float layer_height, const bool linear, const int pass)
    {
        auto  preset_bundle   = m_bundle;
        auto &printer_config  = preset_bundle->printers.get_edited_preset().config;
        auto &filament_config = preset_bundle->filaments.get_edited_preset().config;
        auto &print_config    = preset_bundle->prints.get_edited_preset().config;

        int              extruder_nums       = preset_bundle->get_printer_extruder_count();
        std::vector<int> extruder_types      = printer_config.option<ConfigOptionEnumsGeneric>("extruder_type")->values;
        std::vector<int> nozzle_volume_types = preset_bundle->project_config.option<ConfigOptionEnumsGeneric>("nozzle_volume_type")->values;

        float nozzle_diameter = printer_config.option<ConfigOptionFloats>("nozzle_diameter")->values[0];

        Flow flow = Flow(line_width, layer_height, nozzle_diameter);

        std::vector<double> speed_values;
        speed_values.reserve(extruder_nums * nozzle_volume_types.size());

        for (size_t i = 0; i < extruder_nums; ++i) {
            int    index                         = get_index_for_extruder_parameter(filament_config, "filament_max_volumetric_speed", i, ExtruderType(extruder_types[i]),
                                                                                    NozzleVolumeType(nozzle_volume_types[i]));
            double filament_max_volumetric_speed = filament_config.option<ConfigOptionFloats>("filament_max_volumetric_speed")->get_at(index);
            double cur_flowrate                  = filament_config.option<ConfigOptionFloats>("filament_flow_ratio")->get_at(index);
            double max_speed                     = linear ? filament_max_volumetric_speed / (flow.mm3_per_mm() * (cur_flowrate + (pass == 2 ? 0.035 : 0.05)) / cur_flowrate) :
                                                            filament_max_volumetric_speed / (flow.mm3_per_mm() * (pass == 1 ? 1.2 : 1));

            index = get_index_for_extruder_parameter(print_config, key, i, ExtruderType(extruder_types[i]), NozzleVolumeType(nozzle_volume_types[i]));
            ConfigOptionFloatsNullable *speed_opt = print_config.option<ConfigOptionFloatsNullable>(key);
            double speed_value = std::floor(std::min(speed_opt->values[index], max_speed));
            for (size_t v_id = 0; v_id < nozzle_volume_types.size(); ++v_id) {
                speed_values.emplace_back(speed_value);
            }
        }
        return speed_values;
    }

    // Adjust settings for flowrate calibration
    // For linear mode, pass 1 means normal version while pass 2 mean "for perfectionists" version
    // ORCA: Add pattern parameter
    void adjust_settings_for_flowrate_calib(ModelObjectPtrs& objects, bool linear, int pass, InfillPattern pattern)
    {
        auto print_config = &m_bundle->prints.get_edited_preset().config;
        auto printer_config  = &m_bundle->printers.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;

        /// -- scale --
        // model is created for a 0.4 nozzle, scale z with nozzle size.
        const ConfigOptionFloats* nozzle_diameter_config = printer_config->option<ConfigOptionFloats>("nozzle_diameter");
        std::vector<int> extruder_types         = printer_config->option<ConfigOptionEnumsGeneric>("extruder_type")->values;
        std::vector<int> nozzle_volume_types    = m_bundle->project_config.option<ConfigOptionEnumsGeneric>("nozzle_volume_type")->values;

        assert(nozzle_diameter_config->values.size() > 0);
        float nozzle_diameter = nozzle_diameter_config->values[0];
        float xyScale = nozzle_diameter / 0.6;
        //scale z to have 10 layers
        // 2 bottom, 5 top, 3 sparse infill
        double first_layer_height = print_config->option<ConfigOptionFloat>("initial_layer_print_height")->value;
        double layer_height = nozzle_diameter / 2.0; // prefer 0.2 layer height for 0.4 nozzle
        first_layer_height = std::max(first_layer_height, layer_height);

        float zscale = (first_layer_height + 9 * layer_height) / 2;
        // only enlarge
        if (xyScale > 1.2) {
            scale_all({xyScale, xyScale, zscale});
        } else {
            scale_all({1, 1, zscale});
        }

        auto cur_flowrate = filament_config->option<ConfigOptionFloats>("filament_flow_ratio")->get_at(0); // TODO: per-filament param
        // Cap the speeds for the extrusion the test prints, not the profile's line width and layer height
        const float infill_line_width = nozzle_diameter * 1.2f;
        std::vector<double> internal_solid_speeds = generate_max_speed_parameter_value("internal_solid_infill_speed", infill_line_width, layer_height, linear, pass);
        std::vector<double> top_surface_speeds = generate_max_speed_parameter_value("top_surface_speed", infill_line_width, layer_height, linear, pass);

        // adjust parameters
        for (auto _obj : objects) {
            _obj->ensure_on_bed();
            _obj->config.set_key_value("wall_loops", new ConfigOptionInt(1));
            _obj->config.set_key_value("only_one_wall_top", new ConfigOptionBool(true));
            _obj->config.set_key_value("thick_internal_bridges", new ConfigOptionBool(false));
            _obj->config.set_key_value("enable_extra_bridge_layer", new ConfigOptionEnum<EnableExtraBridgeLayer>(eblDisabled));
            _obj->config.set_key_value("internal_bridge_density", new ConfigOptionPercent(100));
            _obj->config.set_key_value("sparse_infill_density", new ConfigOptionPercent(35));
            _obj->config.set_key_value("min_width_top_surface", new ConfigOptionFloatOrPercent(100,true));
            _obj->config.set_key_value("bottom_shell_layers", new ConfigOptionInt(2));
            _obj->config.set_key_value("top_shell_layers", new ConfigOptionInt(5));
            _obj->config.set_key_value("top_shell_thickness", new ConfigOptionFloat(0));
            _obj->config.set_key_value("bottom_shell_thickness", new ConfigOptionFloat(0));
            _obj->config.set_key_value("detect_thin_wall", new ConfigOptionBool(true));
            _obj->config.set_key_value("filter_out_gap_fill", new ConfigOptionFloat(0));
            _obj->config.set_key_value("sparse_infill_pattern", new ConfigOptionEnum<InfillPattern>(ipRectilinear));
            _obj->config.set_key_value("top_surface_line_width", new ConfigOptionFloatOrPercent(infill_line_width, false));
            _obj->config.set_key_value("internal_solid_infill_line_width", new ConfigOptionFloatOrPercent(infill_line_width, false));
            // ORCA: use the pattern parameter
            _obj->config.set_key_value("top_surface_pattern", new ConfigOptionEnum<InfillPattern>(pattern));
            const auto *top_solid_flow = dynamic_cast<const ConfigOptionFloatsNullable *>(_obj->config.option("top_solid_infill_flow_ratio"));
            _obj->config.set_key_value("top_solid_infill_flow_ratio",
                                       new ConfigOptionFloatsNullable(top_solid_flow ? top_solid_flow->size() : 1, 1.0f));
            _obj->config.set_key_value("infill_direction", new ConfigOptionFloat(45));
            _obj->config.set_key_value("solid_infill_direction", new ConfigOptionFloat(135));
            _obj->config.set_key_value("center_of_surface_pattern", new ConfigOptionEnum<CenterOfSurfacePattern>(CenterOfSurfacePattern::Each_Surface));
            _obj->config.set_key_value("separated_infills", new ConfigOptionBool(false));
            _obj->config.set_key_value("align_infill_direction_to_model", new ConfigOptionBool(true));
            _obj->config.set_key_value("ironing_type", new ConfigOptionEnum<IroningType>(IroningType::NoIroning));
            _obj->config.set_key_value("internal_solid_infill_speed", new ConfigOptionFloatsNullable(internal_solid_speeds));
            _obj->config.set_key_value("top_surface_speed", new ConfigOptionFloatsNullable(top_surface_speeds));
            _obj->config.set_key_value("seam_slope_type", new ConfigOptionEnum<SeamScarfType>(SeamScarfType::None));
            _obj->config.set_key_value("gap_fill_target", new ConfigOptionEnum<GapFillTarget>(GapFillTarget::gftNowhere));
            print_config->set_key_value("max_volumetric_extrusion_rate_slope", new ConfigOptionFloat(0));
            // ORCA: request the calibration's special toolpath order (chords first, center spiral
            // last and inside-out) so opposing directions collide into the tactile lip the test
            // reads. The special order only applies while the fill order is Default, so reset the
            // profile's fill order on the calibration objects; changing the setting on the object
            // afterwards deliberately overrides the special order.
            _obj->config.set_key_value("calib_flowrate_topinfill_special_order", new ConfigOptionBool(true));
            _obj->config.set_key_value("top_surface_fill_order", new ConfigOptionEnum<SurfaceFillOrder>(SurfaceFillOrder::Default));

            // extract flowrate from name, filename format: flowrate_xxx
            std::string obj_name = _obj->name;
            assert(obj_name.length() > 9);
            obj_name = obj_name.substr(9);
            if (obj_name[0] == 'm')
                obj_name[0] = '-';
            // Orca: force set locale to C to avoid parsing error
            const std::string _loc = std::setlocale(LC_NUMERIC, nullptr);
            std::setlocale(LC_NUMERIC,"C");
            auto              modifier  = 1.0f;
            try {
                modifier = stof(obj_name);
            } catch (...) {
            }
            // restore locale
            std::setlocale(LC_NUMERIC, _loc.c_str());

            if(linear)
                _obj->config.set_key_value("print_flow_ratio", new ConfigOptionFloat((cur_flowrate + modifier)/cur_flowrate));
            else
                _obj->config.set_key_value("print_flow_ratio", new ConfigOptionFloat(1.0f + modifier/100.f));

        }

        print_config->set_key_value("layer_height", new ConfigOptionFloat(layer_height));
        print_config->set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
        print_config->set_key_value("initial_layer_print_height", new ConfigOptionFloat(first_layer_height));
        print_config->set_key_value("reduce_crossing_wall", new ConfigOptionBool(true));
        print_config->set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));

    }

    void calib_pa(const Calib_Params& params)
    {
        auto print_config = &m_bundle->prints.get_edited_preset().config;
        auto printer_config = &m_bundle->printers.get_edited_preset().config;
        print_config->set_key_value("overhang_reverse", new ConfigOptionBool(false));
        print_config->set_key_value("precise_z_height", new ConfigOptionBool(false));
        print_config->set_key_value("wipe_inward", new ConfigOptionBool(false));
        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool{false});
        switch (params.mode) {
            case CalibMode::Calib_PA_Line:
                add_model(false, Slic3r::resources_dir() + "/calib/pressure_advance/pressure_advance_test.drc");
                break;
            case CalibMode::Calib_PA_Pattern:
                _calib_pa_pattern(params);
                break;
            case CalibMode::Calib_PA_Tower:
                _calib_pa_tower(params);
                break;
            default: break;
        }
        m_done(params);
    }

    void _calib_pa_pattern(const Calib_Params& params)
    {
        std::vector<double> speeds{params.speeds};
        std::vector<double> accels{params.accelerations};
        /* Set common parameters */
        auto printer_config = &m_bundle->printers.get_edited_preset().config;
        DynamicPrintConfig& print_config = m_bundle->prints.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;
        double nozzle_diameter = printer_config->option<ConfigOptionFloats>("nozzle_diameter")->get_at(0);
        set_config_values<bool, ConfigOptionBoolsNullable>(filament_config, "filament_retract_when_changing_layer", false);
        set_config_values<bool, ConfigOptionBoolsNullable>(filament_config, "filament_wipe", false);
        set_config_values<bool, ConfigOptionBools>(printer_config, "wipe", false);
        set_config_values<bool, ConfigOptionBools>(printer_config, "retract_when_changing_layer", false);
        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool(false));

        //Orca: find acceleration to use in the test
        auto accel = print_config.get_abs_value_at("outer_wall_acceleration", params.extruder_id); // get the outer wall acceleration
        if (accel == 0) // if outer wall accel isnt defined, fall back to inner wall accel
            accel = print_config.get_abs_value_at("inner_wall_acceleration", params.extruder_id);
        if (accel == 0) // if inner wall accel is not defined fall back to default accel
            accel = print_config.get_abs_value_at("default_acceleration", params.extruder_id);
        // Orca: Set all accelerations except first layer, as the first layer accel doesnt affect the PA test since accel
        // is set to the travel accel before printing the pattern.
        if (accels.empty()) {
            accels.assign({accel});
            const std::string msg = "No accelerations provided for calibration. Use default acceleration value " + std::to_string(long(accel)) + "mm/s²";
            m_notes.push_back(msg);
        } else {
            // set max acceleration in case of batch mode to get correct test pattern size
            accel = *std::max_element(accels.begin(), accels.end());
        }
        set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "outer_wall_acceleration", accel);
        print_config.set_key_value( "print_sequence", new ConfigOptionEnum(PrintSequence::ByLayer));

        //Orca: find jerk value to use in the test
        if(!has_junction_deviation(printer_config) && print_config.get_abs_value_at("default_jerk", params.extruder_id) > 0){ // we have set a jerk value
            auto jerk = print_config.get_abs_value_at("outer_wall_jerk", params.extruder_id); // get outer wall jerk
            if (jerk == 0) // if outer wall jerk is not defined, get inner wall jerk
                jerk = print_config.get_abs_value_at("inner_wall_jerk", params.extruder_id);
            if (jerk == 0) // if inner wall jerk is not defined, get the default jerk
                jerk = print_config.get_abs_value_at("default_jerk", params.extruder_id);

            //Orca: Set jerk values. Again first layer jerk should not matter as it is reset to the travel jerk before the
            // first PA pattern is printed.
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "default_jerk", jerk);
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "outer_wall_jerk", jerk);
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "inner_wall_jerk", jerk);
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "top_surface_jerk", jerk);
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "infill_jerk", jerk);
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "travel_jerk", jerk);
        }

        if (has_junction_deviation(printer_config)){
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "default_junction_deviation", 0);
        }

        for (const auto& opt : SuggestedConfigCalibPAPattern().floats_pairs) {
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, opt.first, opt.second[0]);
        }

        for (const auto& opt : SuggestedConfigCalibPAPattern().nozzle_ratio_pairs) {
            print_config.set_key_value(
                opt.first,
                new ConfigOptionFloatOrPercent(nozzle_diameter * opt.second / 100, false)
            );
        }

        for (const auto& opt : SuggestedConfigCalibPAPattern().int_pairs) {
            print_config.set_key_value(
                opt.first,
                new ConfigOptionInt(opt.second)
            );
        }

        print_config.set_key_value(SuggestedConfigCalibPAPattern().brim_pair.first,
            new ConfigOptionEnum<BrimType>(SuggestedConfigCalibPAPattern().brim_pair.second));

        print_config.set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));

        // Orca: Set the outer wall speed to the optimal speed for the test, cap it with max volumetric speed
        if (speeds.empty()) {
            // TODO: per-variant cap
            double speed = CalibPressureAdvance::find_optimal_PA_speed(
                m_bundle->full_config(),
                print_config.get_abs_value("line_width", nozzle_diameter),
                print_config.get_abs_value("layer_height"), 0, 0);
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "outer_wall_speed", speed);

            speeds.assign({speed});
            const std::string msg = "No speeds provided for calibration. Use default optimal speed " + std::to_string(long(speed)) + "mm/s";
            m_notes.push_back(msg);
        } else if (speeds.size() == 1) {
            // If we have single value provided, set speed using global configuration.
            // per-object config is not set in this case
            set_config_values<double, ConfigOptionFloatsNullable>(&print_config, "outer_wall_speed", speeds.front());
        }


        const DynamicPrintConfig full_config = m_bundle->full_config();
        PresetBundle* preset_bundle = m_bundle;
        const bool is_bbl_machine = preset_bundle->is_bbl_vendor();
        // add "handle" cube
        auto *cube = add_cube();

        CalibPressureAdvancePattern pa_pattern(
            params,
            full_config,
            is_bbl_machine,
            *cube,
            m_plate_origin
        );

        /* Having PA pattern configured, we could make a set of polygons resembling N test patterns.
         * We'll arrange this set of polygons, so we would know position of each test pattern and
         * could position test cubes later on
         *
         * We'll take advantage of already existing cube: scale it up to test pattern size to use
         * as a reference for objects arrangement. Polygon is slightly oversized to add spaces between patterns.
         * That arrangement will be used to place 'handle cubes' for each test. */
        auto cube_bb = cube->raw_bounding_box();
        cube->scale((pa_pattern.print_size_x() + 4) / cube_bb.size().x(),
                    (pa_pattern.print_size_y() + 4) / cube_bb.size().y(),
                    pa_pattern.max_layer_z() / cube_bb.size().z());

        arrangement::ArrangePolygons arranged_items;
        {
            arrangement::ArrangeParams ap;
            Points bedpts = arrangement::get_shrink_bedpts(&full_config, ap);

            for(size_t i = 0; i < speeds.size() * accels.size(); i++) {
                arrangement::ArrangePolygon p;
                cube->instances[0]->get_arrange_polygon(&p);
                p.bed_idx = 0;
                arranged_items.emplace_back(p);
            }

            arrangement::arrange(arranged_items, bedpts, ap);
        }

        /* scale cube back to the size of test pattern 'handle' */
        cube_bb = cube->raw_bounding_box();
        cube->scale(pa_pattern.handle_xy_size() / cube_bb.size().x(),
                    pa_pattern.handle_xy_size() / cube_bb.size().y(),
                    pa_pattern.max_layer_z() / cube_bb.size().z());

        /* Set speed and acceleration on per-object basis and arrange anchor object on the plates.
         * Test gcode will be genecated during plate slicing */
        for(size_t test_idx = 0; test_idx < arranged_items.size(); test_idx++) {
            const auto &ai = arranged_items[test_idx];
            size_t plate_idx = arranged_items[test_idx].bed_idx;
            auto tspd = speeds[test_idx % speeds.size()];
            auto tacc = accels[test_idx / speeds.size()];

            /* make an own copy of anchor cube for each test */
            auto obj = test_idx == 0 ? cube : model().add_object(*cube);
            obj->name.assign(std::string("pa_pattern_") + std::to_string(int(tspd)) + std::string("_") + std::to_string(int(tacc)));

            auto &obj_config = obj->config;
            if (speeds.size() > 1)
                obj_config.set_key_value("outer_wall_speed", new ConfigOptionFloatsNullable(1, tspd));
            if (accels.size() > 1)
                obj_config.set_key_value("outer_wall_acceleration", new ConfigOptionFloatsNullable(1, tacc));

            if (plate_idx > 0)
                throw Slic3r::RuntimeError("These speeds and accelerations need more than one plate. Test fewer at a time.");

            const Vec3d obj_offset{unscale<double>(ai.translation(X)),
                                   unscale<double>(ai.translation(Y)),
                                   0};
            obj->instances[0]->set_offset(m_plate_origin + obj_offset + pa_pattern.handle_pos_offset());
            obj->ensure_on_bed();

        }

        // The pattern keeps a reference to `params`; add_pressure_advance_gcode
        // makes its own from the document's copy.
    }

    void _calib_pa_tower(const Calib_Params& params) {
        if (!add_model(false, Slic3r::resources_dir() + "/calib/pressure_advance/tower_with_seam.drc"))
            return;

        auto& print_config = m_bundle->prints.get_edited_preset().config;
        auto printer_config = &m_bundle->printers.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;

        const double nozzle_diameter = printer_config->option<ConfigOptionFloats>("nozzle_diameter")->get_at(0);

        print_config.set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));
        filament_config->set_key_value("slow_down_layer_time", new ConfigOptionFloats{ 1.0f });


        auto& obj_cfg = model().objects[0]->config;

        obj_cfg.set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
        auto full_config = m_bundle->full_config();
        update_speed_parameter("outer_wall_speed");
        update_speed_parameter("inner_wall_speed");
        obj_cfg.set_key_value("seam_position", new ConfigOptionEnum<SeamPosition>(spRear));
        obj_cfg.set_key_value("wall_loops", new ConfigOptionInt(2));
        obj_cfg.set_key_value("top_shell_layers", new ConfigOptionInt(0));
        obj_cfg.set_key_value("bottom_shell_layers", new ConfigOptionInt(0));
        obj_cfg.set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
        obj_cfg.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btEar));
        obj_cfg.set_key_value("brim_object_gap", new ConfigOptionFloat(.0f));
        obj_cfg.set_key_value("brim_ears_max_angle", new ConfigOptionFloat(135.f));
        obj_cfg.set_key_value("brim_width", new ConfigOptionFloat(6.f));
        obj_cfg.set_key_value("seam_slope_type", new ConfigOptionEnum<SeamScarfType>(SeamScarfType::None));
        print_config.set_key_value("max_volumetric_extrusion_rate_slope", new ConfigOptionFloat(0));


        auto new_height = std::ceil((params.end - params.start) / params.step) + 1;
        auto obj_bb = model().objects[0]->bounding_box_exact();
        if (new_height < obj_bb.size().z()) {
            cut_horizontal(0, 0, new_height, ModelObjectCutAttribute::KeepLower);
        }

    }

    // ORCA: Add pattern parameter
    void calib_flowrate(bool is_linear, int pass, InfillPattern pattern) {
        if (pass != 1 && pass != 2)
            return;

        if (is_linear) {
            if (pass == 1)
                add_model(false,
                          (boost::filesystem::path(Slic3r::resources_dir()) / "calib" / "filament_flow" / "Orca-LinearFlow.3mf").string());
            else
                add_model(false,
                          (boost::filesystem::path(Slic3r::resources_dir()) / "calib" / "filament_flow" / "Orca-LinearFlow_fine.3mf").string());
        } else {
            if (pass == 1)
                add_model(false,
                          (boost::filesystem::path(Slic3r::resources_dir()) / "calib" / "filament_flow" / "flowrate-test-pass1.3mf").string());
            else
                add_model(false,
                          (boost::filesystem::path(Slic3r::resources_dir()) / "calib" / "filament_flow" / "flowrate-test-pass2.3mf").string());
        }

        // ORCA: pass the pattern
        adjust_settings_for_flowrate_calib(model().objects, is_linear, pass, pattern);
        auto printer_config = &m_bundle->printers.get_edited_preset().config;
        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool{false});


    }

    void calib_temp(const Calib_Params& params) {
        constexpr double base_temp_tower_nozzle_diameter = 0.4;
        constexpr double base_temp_tower_block_height = 10.0;
        constexpr int base_temp_tower_temp_step = 5;

        if (params.mode != CalibMode::Calib_Temp_Tower)
            return;

        if (!add_model(false, Slic3r::resources_dir() + "/calib/temperature_tower/temperature_tower.drc"))
            return;
        auto printer_config = &m_bundle->printers.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;
        auto start_temp = lround(params.start);
        const ConfigOptionFloats* nozzle_diameter_config = printer_config->option<ConfigOptionFloats>("nozzle_diameter");
        size_t nozzle_id = static_cast<size_t>(std::max(params.extruder_id, 0));
        double nozzle_diameter = base_temp_tower_nozzle_diameter;
        if (nozzle_diameter_config && !nozzle_diameter_config->values.empty()) {
            nozzle_id = std::min(nozzle_id, nozzle_diameter_config->values.size() - 1);
            nozzle_diameter = nozzle_diameter_config->values[nozzle_id];
        }
        if (nozzle_diameter <= 0.0)
            nozzle_diameter = base_temp_tower_nozzle_diameter;

        const double nozzle_scale = nozzle_diameter / base_temp_tower_nozzle_diameter;
        const double block_height = base_temp_tower_block_height;

        // cut upper
        auto obj_bb = model().objects[0]->bounding_box_exact();
        auto block_count = lround((500 - params.end) / base_temp_tower_temp_step + 1);
        if (block_count > 0) {
            // subtract EPSILON offset to avoid cutting at the exact location where the flat surface is
            auto new_height = block_count * block_height - EPSILON;
            if (new_height < obj_bb.size().z()) {
                cut_horizontal(0, 0, new_height, ModelObjectCutAttribute::KeepLower);
            }
        }

        // cut bottom
        obj_bb = model().objects[0]->bounding_box_exact();
        block_count = lround((500 - params.start) / base_temp_tower_temp_step);
        if (block_count > 0) {
            auto new_height = block_count * block_height + EPSILON;
            if (new_height < obj_bb.size().z()) {
                cut_horizontal(0, 0, new_height, ModelObjectCutAttribute::KeepUpper);
            }
        }

        if (params.nozzle_based_resize && std::abs(nozzle_scale - 1.0) > EPSILON)
            model().objects[0]->scale(nozzle_scale, nozzle_scale, nozzle_scale);

        model().objects[0]->ensure_on_bed();

        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool{false});
        set_config_values<int, ConfigOptionInts>(filament_config, "nozzle_temperature_initial_layer", (int) start_temp);
        set_config_values<int, ConfigOptionInts>(filament_config, "nozzle_temperature", (int) start_temp);
        // When resizing is disabled the 0.4 mm / 0.2 mm reference model is printed as-is (preset layer height kept).
        if (params.nozzle_based_resize)
            model().objects[0]->config.set_key_value("layer_height", new ConfigOptionFloat(nozzle_diameter/2));
        model().objects[0]->config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btOuterOnly));
        model().objects[0]->config.set_key_value("brim_width", new ConfigOptionFloat(5.0));
        model().objects[0]->config.set_key_value("brim_object_gap", new ConfigOptionFloat(0.0));
        model().objects[0]->config.set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
        model().objects[0]->config.set_key_value("seam_slope_type", new ConfigOptionEnum<SeamScarfType>(SeamScarfType::None));
        model().objects[0]->config.set_key_value("overhang_reverse", new ConfigOptionBool(false));
        model().objects[0]->config.set_key_value("precise_z_height", new ConfigOptionBool(false));

        auto print_config = &m_bundle->prints.get_edited_preset().config;
        print_config->set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));
        if (params.nozzle_based_resize)
            print_config->set_key_value("initial_layer_print_height", new ConfigOptionFloat(nozzle_diameter/2));



        m_done(params);
    }

    void calib_max_vol_speed(const Calib_Params& params)
    {
        if (params.mode != CalibMode::Calib_Vol_speed_Tower)
            return;
        if (!add_model(false, Slic3r::resources_dir() + "/calib/volumetric_speed/SpeedTestStructure.drc"))
            return;

        auto print_config = &m_bundle->prints.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;
        auto printer_config = &m_bundle->printers.get_edited_preset().config;
        auto obj = model().objects[0];
        auto& obj_cfg = obj->config;

        auto bed_shape = printer_config->option<ConfigOptionPoints>("printable_area")->values;
        BoundingBoxf bed_ext = get_extents(bed_shape);
        auto scale_obj = (bed_ext.size().x() - 10) / obj->bounding_box_exact().size().x();
        if (scale_obj < 1.0)
            obj->scale(scale_obj, 1, 1);

        const ConfigOptionFloats* nozzle_diameter_config = printer_config->option<ConfigOptionFloats>("nozzle_diameter");
        assert(nozzle_diameter_config->values.size() > 0);
        double nozzle_diameter = nozzle_diameter_config->values[0];
        double line_width = nozzle_diameter * 1.75;
        double layer_height = nozzle_diameter * 0.8;

        auto max_lh = printer_config->option<ConfigOptionFloats>("max_layer_height");
        for (size_t i = 0; i < max_lh->values.size(); ++i) {
            if (max_lh->values[i] < layer_height)
                max_lh->values[i] = layer_height;
        }

        const double filament_max_volumetric_speed = filament_config->option<ConfigOptionFloats>("filament_max_volumetric_speed")->get_at(0);
        set_config_values<double, ConfigOptionFloats>(filament_config, "filament_max_volumetric_speed", std::max(filament_max_volumetric_speed, 200.0));
        filament_config->set_key_value("slow_down_layer_time", new ConfigOptionFloats{0.0});
        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool{false});
        obj_cfg.set_key_value("enable_overhang_speed", new ConfigOptionBoolsNullable(1, false));
        obj_cfg.set_key_value("wall_loops", new ConfigOptionInt(1));
        obj_cfg.set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
        obj_cfg.set_key_value("top_shell_layers", new ConfigOptionInt(0));
        obj_cfg.set_key_value("bottom_shell_layers", new ConfigOptionInt(0));
        obj_cfg.set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
        obj_cfg.set_key_value("outer_wall_line_width", new ConfigOptionFloatOrPercent(line_width, false));
        obj_cfg.set_key_value("layer_height", new ConfigOptionFloat(layer_height));
        obj_cfg.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btOuterAndInner));
        obj_cfg.set_key_value("brim_width", new ConfigOptionFloat(5.0));
        obj_cfg.set_key_value("brim_object_gap", new ConfigOptionFloat(0.0));
        obj_cfg.set_key_value("precise_z_height", new ConfigOptionBool(false));
        print_config->set_key_value("timelapse_type", new ConfigOptionEnum<TimelapseType>(tlTraditional));
        print_config->set_key_value("spiral_mode", new ConfigOptionBool(true));
        print_config->set_key_value("spiral_starting_flow_ratio", new ConfigOptionFloat(1));
        print_config->set_key_value("max_volumetric_extrusion_rate_slope", new ConfigOptionFloat(0));
        print_config->set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));


        //  cut upper
        auto obj_bb = obj->bounding_box_exact();
        auto height = (params.end - params.start + 1) / params.step;
        if (height < obj_bb.size().z()) {
            cut_horizontal(0, 0, height, ModelObjectCutAttribute::KeepLower);
        }


        auto new_params  = params;
        auto mm3_per_mm  = Flow(line_width, layer_height, nozzle_diameter).mm3_per_mm() * filament_config->option<ConfigOptionFloatsNullable>("filament_flow_ratio")->get_at(0);
        new_params.end   = params.end / mm3_per_mm;
        new_params.start = params.start / mm3_per_mm;
        new_params.step  = params.step / mm3_per_mm;

        m_done(new_params);
    }

    void calib_retraction(const Calib_Params& params)
    {
        if (params.mode != CalibMode::Calib_Retraction_tower)
            return;

        if (!add_model(false, Slic3r::resources_dir() + "/calib/retraction/retraction_tower.drc"))
            return;

        auto print_config = &m_bundle->prints.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;
        auto printer_config = &m_bundle->printers.get_edited_preset().config;
        auto obj = model().objects[0];

        print_config->set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));
        print_config->set_key_value("wipe_inward", new ConfigOptionBool(false));

        float nozzle_diameter = printer_config->option<ConfigOptionFloats>("nozzle_diameter")->get_at(0);
        float layer_height;
        if (nozzle_diameter <= 0.1f) {
            layer_height = 0.05f;
        } else if (nozzle_diameter <= 0.2f) {
            layer_height = 0.1f;
        } else {
            layer_height = 0.2f;
        }

        auto max_lh = printer_config->option<ConfigOptionFloats>("max_layer_height");
        for (size_t i = 0; i < max_lh->values.size(); ++i) {
            if (max_lh->values[i] < layer_height) max_lh->values[i] = layer_height;
        }

        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool{false});
        printer_config->set_key_value("use_firmware_retraction", new ConfigOptionBool(false));
        obj->config.set_key_value("wall_loops", new ConfigOptionInt(2));
        obj->config.set_key_value("top_shell_layers", new ConfigOptionInt(0));
        obj->config.set_key_value("bottom_shell_layers", new ConfigOptionInt(3));
        obj->config.set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
        print_config->set_key_value("initial_layer_print_height", new ConfigOptionFloat(layer_height));
        obj->config.set_key_value("layer_height", new ConfigOptionFloat(layer_height));
        obj->config.set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
        obj->config.set_key_value("seam_position", new ConfigOptionEnum<SeamPosition>(spAligned));
        obj->config.set_key_value("wall_sequence", new ConfigOptionEnum<WallSequence>(WallSequence::InnerOuter));
        obj->config.set_key_value("overhang_reverse", new ConfigOptionBool(false));
        obj->config.set_key_value("precise_z_height", new ConfigOptionBool(false));
        obj->config.set_key_value("seam_slope_type", new ConfigOptionEnum<SeamScarfType>(SeamScarfType::None));



        //  cut upper
        auto obj_bb = obj->bounding_box_exact();
        auto height = 1.0 + 0.4 + ((params.end - params.start)) / params.step - EPSILON;
        if (height < obj_bb.size().z()) {
            cut_horizontal(0, 0, height, ModelObjectCutAttribute::KeepLower);
        }

        m_done(params);
    }

    void calib_VFA(const Calib_Params& params)
    {
        if (params.mode != CalibMode::Calib_VFA_Tower)
            return;

        if (!add_model(false, Slic3r::resources_dir() + "/calib/vfa/vfa.drc"))
            return;
        auto print_config = &m_bundle->prints.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;
        auto printer_config  = &m_bundle->printers.get_edited_preset().config;

        const ConfigOptionFloats* nozzle_diameter_config = printer_config->option<ConfigOptionFloats>("nozzle_diameter");
        size_t nozzle_id = static_cast<size_t>(std::max(params.extruder_id, 0));
        double nozzle_diameter = vfa_base_nozzle_diameter;
        if (nozzle_diameter_config && !nozzle_diameter_config->values.empty()) {
            nozzle_id = std::min(nozzle_id, nozzle_diameter_config->values.size() - 1);
            nozzle_diameter = nozzle_diameter_config->values[nozzle_id];
        }
        if (nozzle_diameter <= 0.0)
            nozzle_diameter = vfa_base_nozzle_diameter;

        // Resolved layer height: use the (possibly auto-adjusted) value from the dialog, else default to nozzle/2.
        double layer_height = params.vfa_layer_height > 0.0 ? params.vfa_layer_height : nozzle_diameter / 2.0;

        // cut upper (on the unscaled model, using the base block height); the scaling below keeps the physical
        // block height (vfa_layers_per_block * layer_height) in sync with the speed stepping in GCode::process_layer.
        // Subtract EPSILON (as the temperature tower does) so the cut lands just below the flat block surface instead
        // of exactly on it, which would otherwise add a degenerate extra layer.
        auto obj_bb = model().objects[0]->bounding_box_exact();
        auto height = vfa_base_block_height * ((params.end - params.start) / params.step + 1) - EPSILON;
        if (height < obj_bb.size().z()) {
            cut_horizontal(0, 0, height, ModelObjectCutAttribute::KeepLower);
        }

        // When resizing is enabled, XY scales with the nozzle (footprint / line width) and Z scales so each base
        // block becomes vfa_layers_per_block layers of the resolved layer height. When disabled the 0.4 mm / 0.2 mm
        // reference model is printed as-is (preset layer height kept).
        if (params.nozzle_based_resize) {
            const double xy_scale = nozzle_diameter / vfa_base_nozzle_diameter;
            const double z_scale  = (vfa_layers_per_block * layer_height) / vfa_base_block_height;
            if (std::abs(xy_scale - 1.0) > EPSILON || std::abs(z_scale - 1.0) > EPSILON)
                model().objects[0]->scale(xy_scale, xy_scale, z_scale);
        }

        model().objects[0]->ensure_on_bed();

        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool{false});
        filament_config->set_key_value("slow_down_layer_time", new ConfigOptionFloats { 0.0 });
        set_config_values<bool, ConfigOptionBoolsNullable>(print_config, "enable_overhang_speed", false);
        print_config->set_key_value("timelapse_type", new ConfigOptionEnum<TimelapseType>(tlTraditional));
        print_config->set_key_value("wall_loops", new ConfigOptionInt(1));
        print_config->set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
        print_config->set_key_value("top_shell_layers", new ConfigOptionInt(0));
        print_config->set_key_value("bottom_shell_layers", new ConfigOptionInt(1));
        print_config->set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
        print_config->set_key_value("detect_thin_wall", new ConfigOptionBool(false));
        print_config->set_key_value("spiral_mode", new ConfigOptionBool(true));
        print_config->set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));
        print_config->set_key_value("precise_z_height", new ConfigOptionBool(false));
        if (params.nozzle_based_resize) {
            print_config->set_key_value("initial_layer_print_height", new ConfigOptionFloat(layer_height));
            model().objects[0]->config.set_key_value("layer_height", new ConfigOptionFloat(layer_height));
        }
        model().objects[0]->config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btOuterOnly));
        model().objects[0]->config.set_key_value("brim_width", new ConfigOptionFloat(3.0));
        model().objects[0]->config.set_key_value("brim_object_gap", new ConfigOptionFloat(0.0));


        // Pass the resolved layer height on (only meaningful when resized). GCode's VFA stepping is layer-based, so
        // it does not require it, but keep it consistent with the geometry.
        Calib_Params calib_params = params;
        calib_params.vfa_layer_height = params.nozzle_based_resize ? layer_height : 0.0;
        m_done(calib_params);
    }

    void calib_input_shaping_freq(const Calib_Params& params)
    {
        if (params.mode != CalibMode::Calib_Input_shaping_freq)
            return;

        if (!add_model(false, Slic3r::resources_dir() + (params.test_model < 1 ? "/calib/input_shaping/ringing_tower.drc" : "/calib/input_shaping/fast_tower_test.drc")))
            return;
        auto print_config = &m_bundle->prints.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;
        auto printer_config  = &m_bundle->printers.get_edited_preset().config;
        const auto gcode_flavor_option = printer_config->option<ConfigOptionEnum<GCodeFlavor>>("gcode_flavor");

        if (has_junction_deviation(printer_config)) {
            printer_config->set_key_value("machine_max_junction_deviation", new ConfigOptionFloats {(std::max(printer_config->option<ConfigOptionFloats>("machine_max_junction_deviation")->values.front(), 0.25))});
            set_config_values<double, ConfigOptionFloatsNullable>(print_config, "default_junction_deviation", 0);
        } else {
            const double jerk_value = (gcode_flavor_option && gcode_flavor_option->value == GCodeFlavor::gcfKlipper) ? 5.0 : 10.0;
            printer_config->set_key_value("machine_max_jerk_x", new ConfigOptionFloats{std::max(printer_config->option<ConfigOptionFloats>("machine_max_jerk_x")->values.front(), jerk_value)});
            printer_config->set_key_value("machine_max_jerk_y", new ConfigOptionFloats{std::max(printer_config->option<ConfigOptionFloats>("machine_max_jerk_y")->values.front(), jerk_value)});
            set_config_values<double, ConfigOptionFloatsNullable>(print_config, "default_jerk", 0);
        }

        zero_pressure_advance_where_disabled(filament_config);

        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool{false});
        printer_config->set_key_value("input_shaping_emit", new ConfigOptionBool{false});
        filament_config->set_key_value("slow_down_layer_time", new ConfigOptionFloats { 0.0 });
        filament_config->set_key_value("slow_down_min_speed", new ConfigOptionFloats { 0.0 });
        filament_config->set_key_value("slow_down_for_layer_cooling", new ConfigOptionBools{false});
        print_config->set_key_value("layer_height", new ConfigOptionFloat(0.2));
        set_config_values<bool, ConfigOptionBools>(print_config, "enable_overhang_speed", false);
        // A 100% factor sends Klipper MINIMUM_CRUISE_RATIO=0 with every acceleration change, for the whole test.
        print_config->set_key_value("accel_to_decel_enable", new ConfigOptionBool(true));
        print_config->set_key_value("accel_to_decel_factor", new ConfigOptionPercent(100));
        print_config->set_key_value("timelapse_type", new ConfigOptionEnum<TimelapseType>(tlTraditional));
        print_config->set_key_value("wall_loops", new ConfigOptionInt(1));
        print_config->set_key_value("top_shell_layers", new ConfigOptionInt(0));
        print_config->set_key_value("bottom_shell_layers", new ConfigOptionInt(1));
        print_config->set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
        print_config->set_key_value("detect_thin_wall", new ConfigOptionBool(false));
        print_config->set_key_value("spiral_mode", new ConfigOptionBool(true));
        print_config->set_key_value("spiral_mode_smooth", new ConfigOptionBool(false));
        print_config->set_key_value("bottom_surface_pattern", new ConfigOptionEnum<InfillPattern>(ipRectilinear));
        const double machine_max_speed = std::min(printer_config->option<ConfigOptionFloats>("machine_max_speed_x")->get_at(0), printer_config->option<ConfigOptionFloats>("machine_max_speed_y")->get_at(0));
        const double machine_max_acceleration = printer_config->option<ConfigOptionFloats>("machine_max_acceleration_extruding")->get_at(0);
        set_config_values<double, ConfigOptionFloatsNullable>(print_config, "outer_wall_speed", machine_max_speed);
        set_config_values<double, ConfigOptionFloatsNullable>(print_config, "default_acceleration", machine_max_acceleration);
        set_config_values<double, ConfigOptionFloatsNullable>(print_config, "outer_wall_acceleration", machine_max_acceleration);
        print_config->set_key_value("precise_z_height", new ConfigOptionBool(false));
        model().objects[0]->config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btOuterOnly));
        model().objects[0]->config.set_key_value("brim_width", new ConfigOptionFloat(3.0));
        model().objects[0]->config.set_key_value("brim_object_gap", new ConfigOptionFloat(0.0));


        m_done(params);
    }

    void calib_input_shaping_damp(const Calib_Params& params)
    {
        if (params.mode != CalibMode::Calib_Input_shaping_damp)
            return;

        if (!add_model(false, Slic3r::resources_dir() + (params.test_model < 1 ? "/calib/input_shaping/ringing_tower.drc" : "/calib/input_shaping/fast_tower_test.drc")))
            return;
        auto print_config = &m_bundle->prints.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;
        auto printer_config  = &m_bundle->printers.get_edited_preset().config;
        const auto gcode_flavor_option = printer_config->option<ConfigOptionEnum<GCodeFlavor>>("gcode_flavor");

        if (has_junction_deviation(printer_config)) {
            printer_config->set_key_value("machine_max_junction_deviation", new ConfigOptionFloats {(std::max(printer_config->option<ConfigOptionFloats>("machine_max_junction_deviation")->values.front(), 0.25))});
            set_config_values<double, ConfigOptionFloatsNullable>(print_config, "default_junction_deviation", 0);
        } else {
            const double jerk_value = (gcode_flavor_option && gcode_flavor_option->value == GCodeFlavor::gcfKlipper) ? 5.0 : 10.0;
            printer_config->set_key_value("machine_max_jerk_x", new ConfigOptionFloats{std::max(printer_config->option<ConfigOptionFloats>("machine_max_jerk_x")->values.front(), jerk_value)});
            printer_config->set_key_value("machine_max_jerk_y", new ConfigOptionFloats{std::max(printer_config->option<ConfigOptionFloats>("machine_max_jerk_y")->values.front(), jerk_value)});
            set_config_values<double, ConfigOptionFloatsNullable>(print_config, "default_jerk", 0);
        }

        zero_pressure_advance_where_disabled(filament_config);

        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool{false});
        printer_config->set_key_value("input_shaping_emit", new ConfigOptionBool{false});
        filament_config->set_key_value("slow_down_layer_time", new ConfigOptionFloats { 0.0 });
        filament_config->set_key_value("slow_down_min_speed", new ConfigOptionFloats { 0.0 });
        filament_config->set_key_value("slow_down_for_layer_cooling", new ConfigOptionBools{false});
        set_config_values<bool, ConfigOptionBools>(print_config, "enable_overhang_speed", false);
        // A 100% factor sends Klipper MINIMUM_CRUISE_RATIO=0 with every acceleration change, for the whole test.
        print_config->set_key_value("accel_to_decel_enable", new ConfigOptionBool(true));
        print_config->set_key_value("accel_to_decel_factor", new ConfigOptionPercent(100));
        print_config->set_key_value("timelapse_type", new ConfigOptionEnum<TimelapseType>(tlTraditional));
        print_config->set_key_value("wall_loops", new ConfigOptionInt(1));
        print_config->set_key_value("top_shell_layers", new ConfigOptionInt(0));
        print_config->set_key_value("bottom_shell_layers", new ConfigOptionInt(1));
        print_config->set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
        print_config->set_key_value("detect_thin_wall", new ConfigOptionBool(false));
        print_config->set_key_value("spiral_mode", new ConfigOptionBool(true));
        print_config->set_key_value("spiral_mode_smooth", new ConfigOptionBool(false));
        print_config->set_key_value("bottom_surface_pattern", new ConfigOptionEnum<InfillPattern>(ipRectilinear));
        const double machine_max_speed = std::min(printer_config->option<ConfigOptionFloats>("machine_max_speed_x")->get_at(0), printer_config->option<ConfigOptionFloats>("machine_max_speed_y")->get_at(0));
        const double machine_max_acceleration = printer_config->option<ConfigOptionFloats>("machine_max_acceleration_extruding")->get_at(0);
        set_config_values<double, ConfigOptionFloatsNullable>(print_config, "outer_wall_speed", machine_max_speed);
        set_config_values<double, ConfigOptionFloatsNullable>(print_config, "default_acceleration", machine_max_acceleration);
        set_config_values<double, ConfigOptionFloatsNullable>(print_config, "outer_wall_acceleration", machine_max_acceleration);
        print_config->set_key_value("precise_z_height", new ConfigOptionBool(false));
        model().objects[0]->config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btOuterOnly));
        model().objects[0]->config.set_key_value("brim_width", new ConfigOptionFloat(3.0));
        model().objects[0]->config.set_key_value("brim_object_gap", new ConfigOptionFloat(0.0));


        m_done(params);
    }

    void Calib_Cornering(const Calib_Params& params)
    {
        if (params.mode != CalibMode::Calib_Cornering)
            return;

        const std::string cornering_model_path = params.test_model == 0
            ? "/calib/input_shaping/ringing_tower.drc"
            : (params.test_model == 1 ? "/calib/input_shaping/fast_tower_test.drc" : "/calib/cornering/SCV-V2.drc");
        if (!add_model(false, Slic3r::resources_dir() + cornering_model_path))
            return;
        auto print_config = &m_bundle->prints.get_edited_preset().config;
        auto filament_config = &m_bundle->filaments.get_edited_preset().config;
        auto printer_config  = &m_bundle->printers.get_edited_preset().config;

        if (has_junction_deviation(printer_config)) {
            printer_config->set_key_value("machine_max_junction_deviation", new ConfigOptionFloats{params.end});
            set_config_values<double, ConfigOptionFloatsNullable>(print_config, "default_junction_deviation", 0);
        } else {
            printer_config->set_key_value("machine_max_jerk_x", new ConfigOptionFloats{params.end});
            printer_config->set_key_value("machine_max_jerk_y", new ConfigOptionFloats{params.end});
            set_config_values<double, ConfigOptionFloatsNullable>(print_config, "default_jerk", 0);
        }

        zero_pressure_advance_where_disabled(filament_config);

        printer_config->set_key_value("resonance_avoidance", new ConfigOptionBool{false});
        printer_config->set_key_value("input_shaping_emit", new ConfigOptionBool{true});
        printer_config->set_key_value("input_shaping_type", new ConfigOptionEnum<InputShaperType>(InputShaperType::Disable));
        filament_config->set_key_value("slow_down_layer_time", new ConfigOptionFloats { 0.0 });
        filament_config->set_key_value("slow_down_min_speed", new ConfigOptionFloats { 0.0 });
        filament_config->set_key_value("slow_down_for_layer_cooling", new ConfigOptionBools{false});
        const double filament_max_volumetric_speed = filament_config->option<ConfigOptionFloats>("filament_max_volumetric_speed")->get_at(0);
        filament_config->set_key_value("filament_max_volumetric_speed", new ConfigOptionFloats{std::max(filament_max_volumetric_speed, 200.0)});
        set_config_values<bool, ConfigOptionBools>(print_config, "enable_overhang_speed", false);
        print_config->set_key_value("timelapse_type", new ConfigOptionEnum<TimelapseType>(tlTraditional));
        print_config->set_key_value("wall_loops", new ConfigOptionInt(1));
        print_config->set_key_value("top_shell_layers", new ConfigOptionInt(0));
        print_config->set_key_value("bottom_shell_layers", new ConfigOptionInt(1));
        print_config->set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
        print_config->set_key_value("detect_thin_wall", new ConfigOptionBool(false));
        print_config->set_key_value("spiral_mode", new ConfigOptionBool(true));
        print_config->set_key_value("spiral_mode_smooth", new ConfigOptionBool(false));
        print_config->set_key_value("bottom_surface_pattern", new ConfigOptionEnum<InfillPattern>(ipRectilinear));
        const double machine_max_speed = std::min(printer_config->option<ConfigOptionFloats>("machine_max_speed_x")->get_at(0), printer_config->option<ConfigOptionFloats>("machine_max_speed_y")->get_at(0));
        const double machine_max_acceleration = printer_config->option<ConfigOptionFloats>("machine_max_acceleration_extruding")->get_at(0);
        set_config_values<double, ConfigOptionFloatsNullable>(print_config, "outer_wall_speed", machine_max_speed);
        set_config_values<double, ConfigOptionFloatsNullable>(print_config, "default_acceleration", machine_max_acceleration);
        set_config_values<double, ConfigOptionFloatsNullable>(print_config, "outer_wall_acceleration", machine_max_acceleration);
        print_config->set_key_value("precise_z_height", new ConfigOptionBool(false));
        model().objects[0]->config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btOuterOnly));
        model().objects[0]->config.set_key_value("brim_width", new ConfigOptionFloat(3.0));
        model().objects[0]->config.set_key_value("brim_object_gap", new ConfigOptionFloat(0.0));


        m_done(params);
    }
};

} // namespace

std::string calibration_problem(const Calib_Params &params, const FlowTest &flow, const PresetBundle &bundle)
{
    if (is_belt_printer(bundle))
        return "Calibration tests for belt printers are not supported here yet.";
    for (const double value : {params.start, params.end, params.step, params.freqStartX, params.freqEndX,
                               params.freqStartY, params.freqEndY, params.vfa_layer_height})
        if (!std::isfinite(value))
            return "Please input valid values.";
    const bool   reprap   = gcode_flavor(bundle) == gcfRepRapFirmware;
    const double epsilon  = 1e-9;
    const bool   too_long = params.step > 0 && (params.end - params.start) / params.step > 100000.;
    switch (params.mode) {
    case CalibMode::Calib_PA_Line:
    case CalibMode::Calib_PA_Pattern:
    case CalibMode::Calib_PA_Tower:
        if (params.start < 0 || params.step < 10 * EPSILON || params.end < params.start + params.step - epsilon || too_long)
            return "Please input valid values:\nStart PA: >= 0.0\nEnd PA: > Start PA\nPA step: >= 0.001";
        for (const auto *list : {&params.accelerations, &params.speeds})
            for (const double value : *list)
                if (!std::isfinite(value) || value < 1.)
                    return "Please input valid values.";
        if (!params.accelerations.empty() && !params.speeds.empty() &&
            *std::min_element(params.accelerations.begin(), params.accelerations.end()) <=
                *std::max_element(params.speeds.begin(), params.speeds.end()))
            return "Acceleration values must be greater than speed values.\nPlease verify the inputs.";
        return {};
    case CalibMode::Calib_Flow_Rate:
        return flow.pass == 1 || flow.pass == 2 ? std::string() : "Please input valid values.";
    case CalibMode::Calib_Temp_Tower:
        if (params.start > 500 || params.end < 155 || params.end > params.start - 5)
            return "Please input valid values:\nStart temp: <= 500\nEnd temp: >= 155\nStart temp >= End temp + 5";
        return {};
    case CalibMode::Calib_Vol_speed_Tower:
        if (params.start <= 0 || params.step <= 0 || params.end < params.start + params.step - epsilon || too_long)
            return "Please input valid values:\nstart > 0\nstep >= 0\nend > start + step";
        return {};
    case CalibMode::Calib_VFA_Tower:
        if (params.start <= 10 || params.step <= 0 || params.end < params.start + params.step - epsilon || too_long)
            return "Please input valid values:\nstart > 10\nstep >= 0\nend > start + step";
        return {};
    case CalibMode::Calib_Retraction_tower:
        if (params.start < 0 || params.step <= 0 || params.end < params.start + params.step - epsilon || too_long)
            return "Please input valid values:\nstart > 0\nstep >= 0\nend > start + step";
        return {};
    case CalibMode::Calib_Input_shaping_freq:
        if (params.freqStartX < 0 || params.freqEndX > 500 || params.freqStartX >= params.freqEndX ||
            (!reprap && (params.freqStartY < 0 || params.freqEndY > 500 || params.freqStartY >= params.freqEndY)))
            return "Please input valid values:\n(0 < FreqStart < FreqEnd < 500)";
        if (params.start < 0 || params.start >= 1)
            return "Please input a valid damping factor (0 < Damping/zeta factor <= 1)";
        return {};
    case CalibMode::Calib_Input_shaping_damp:
        if (params.freqStartX < 0 || params.freqStartX > 500 ||
            (!reprap && (params.freqStartY < 0 || params.freqStartY > 500)))
            return "Please input valid values:\n(0 < Freq < 500)";
        if (params.start < 0 || params.end > 1 || params.start >= params.end)
            return "Please input a valid damping factor (0 <= DampingStart < DampingEnd <= 1)";
        return {};
    case CalibMode::Calib_Cornering: {
        const bool deviation = uses_junction_deviation(bundle);
        if (params.start < 0 || params.end > (deviation ? 0.3 : 100.) || params.start >= params.end)
            return std::string("Please input valid values:\n(0 <= Cornering <= ") + (deviation ? "0.300)" : "100.000)");
        return {};
    }
    default: return "Unknown calibration test.";
    }
}

GCodeFlavor gcode_flavor(const PresetBundle &bundle)
{
    const auto *option = bundle.printers.get_edited_preset().config.option<ConfigOptionEnum<GCodeFlavor>>("gcode_flavor");
    return option ? option->value : gcfMarlinLegacy;
}

bool uses_junction_deviation(const PresetBundle &bundle)
{
    const auto *option = bundle.printers.get_edited_preset().config.option<ConfigOptionFloats>("machine_max_junction_deviation");
    return gcode_flavor(bundle) == gcfMarlinFirmware && option && !option->values.empty() && option->values[0] > 0;
}

// get_shaper_type_values() of calib_dlg.cpp
std::vector<std::string> input_shaper_names(const PresetBundle &bundle)
{
    const auto               &config = bundle.printers.get_edited_preset().config;
    const ConfigOptionDef    *def    = config.def()->get("input_shaping_type");
    std::vector<std::string>  values;
    for (const InputShaperType type : input_shaper_types_for_flavor(gcode_flavor(bundle))) {
        const size_t index = static_cast<size_t>(type);
        if (type != InputShaperType::Disable && def && index < def->enum_values.size())
            values.push_back(def->enum_values[index]);
    }
    if (values.empty())
        values.push_back(def && !def->enum_values.empty() ? def->enum_values.front() : "Default");
    return values;
}

// The numbers VFA_Test_Dlg::on_start works with.
WallSpeedLimits wall_speed_limits(const PresetBundle &bundle)
{
    const auto &printer  = bundle.printers.get_edited_preset().config;
    const auto &print    = bundle.prints.get_edited_preset().config;
    const auto &filament = bundle.filaments.get_edited_preset().config;
    const auto  first    = [](const ConfigOptionFloats *option, double fallback) {
        return option == nullptr || option->values.empty() ? fallback : option->values.front();
    };
    WallSpeedLimits limits;
    const double nozzle = first(printer.option<ConfigOptionFloats>("nozzle_diameter"), vfa_base_nozzle_diameter);
    limits.max_volumetric_speed = first(filament.option<ConfigOptionFloats>("filament_max_volumetric_speed"), 0.);
    if (nozzle <= 0. || limits.max_volumetric_speed <= 0.)
        return limits;
    double line_width = print.get_abs_value("outer_wall_line_width", nozzle);
    if (line_width <= 0.)
        line_width = print.get_abs_value("line_width", nozzle);
    if (line_width <= 0.)
        line_width = nozzle;
    const auto limit = [&](double height) {
        const double area = Flow(line_width, height, nozzle).mm3_per_mm();
        return LayerSpeedLimit{height, area > 0. ? limits.max_volumetric_speed / area : 1e9};
    };
    limits.resized = limit(nozzle / 2.);
    double height = nozzle / 2.;
    if (const auto *option = print.option<ConfigOptionFloat>("layer_height"); option && option->value > 0.)
        height = option->value;
    limits.preset          = limit(height);
    const double lowest    = first(printer.option<ConfigOptionFloats>("min_layer_height"), 0.);
    const double highest   = first(printer.option<ConfigOptionFloats>("max_layer_height"), 0.);
    std::vector<double> heights;
    for (const auto &preset : bundle.prints.get_presets()) {
        const auto *option = preset.config.option<ConfigOptionFloat>("layer_height");
        if (!preset.is_compatible || preset.is_default || option == nullptr || option->value <= 0. ||
            (lowest > 0. && option->value < lowest - 1e-6) || (highest > 0. && option->value > highest + 1e-6))
            continue;
        heights.push_back(option->value);
    }
    std::sort(heights.begin(), heights.end());
    heights.erase(std::unique(heights.begin(), heights.end(), [](double a, double b) { return std::abs(a - b) < 1e-6; }),
                  heights.end());
    for (const double value : heights)
        limits.profiles.push_back(limit(value));
    return limits;
}

bool is_belt_printer(const PresetBundle &bundle)
{
    const auto *option = bundle.printers.get_edited_preset().config.option<ConfigOptionBool>("belt_printer");
    return option != nullptr && option->value;
}

CalibrationResult run_calibration(Model &model, PresetBundle &bundle, const Calib_Params &params,
                                  const FlowTest &flow, const Vec3d &plate_origin, const Vec2d &plate_centre)
{
    Runner runner(model, bundle, plate_origin, plate_centre);
    switch (params.mode) {
    case CalibMode::Calib_PA_Line:
    case CalibMode::Calib_PA_Pattern:
    case CalibMode::Calib_PA_Tower: runner.calib_pa(params); break;
    case CalibMode::Calib_Flow_Rate:
        runner.calib_flowrate(flow.linear, flow.pass, flow.monotonic ? ipMonotonic : ipArchimedeanChords);
        break;
    case CalibMode::Calib_Temp_Tower: runner.calib_temp(params); break;
    case CalibMode::Calib_Vol_speed_Tower: runner.calib_max_vol_speed(params); break;
    case CalibMode::Calib_VFA_Tower: runner.calib_VFA(params); break;
    case CalibMode::Calib_Retraction_tower: runner.calib_retraction(params); break;
    case CalibMode::Calib_Input_shaping_freq: runner.calib_input_shaping_freq(params); break;
    case CalibMode::Calib_Input_shaping_damp: runner.calib_input_shaping_damp(params); break;
    case CalibMode::Calib_Cornering: runner.Calib_Cornering(params); break;
    default: throw Slic3r::RuntimeError("unknown calibration test");
    }
    return {std::move(runner.m_params), std::move(runner.m_notes)};
}

// Plater::_calib_pa_pattern_gen_gcode for the plate being sliced.
void add_pressure_advance_gcode(Model &plate_model, const Calib_Params &params,
                                const DynamicPrintConfig &config, bool is_bbl_machine, const Vec3d &plate_origin,
                                int plate_index)
{
    std::vector<CustomGCode::Info> mgc;
    for (ModelObject *object : plate_model.objects)
        mgc.emplace_back(CalibPressureAdvancePattern(params, config, is_bbl_machine, *object, plate_origin).generate_custom_gcodes(config, is_bbl_machine, *object, plate_origin));
    if (mgc.empty())
        return;
    CustomGCode::Info &merged = plate_model.plates_custom_gcodes[plate_index];
    merged                    = std::move(mgc.front());
    for (size_t i = 0; i < merged.gcodes.size(); ++i)
        for (size_t other = 1; other < mgc.size(); ++other)
            merged.gcodes[i].extra += mgc[other].gcodes.at(i).extra;
}

} // namespace orcapad
