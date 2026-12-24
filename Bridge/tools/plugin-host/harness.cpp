// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors
//
// Runs Sources/OrcaPython and Resources/Plugins on Linux with a real plugin,
// standing in for the app. Driven by run.py over stdin/stdout, one JSON
// message a line:
//   -> {"call": function, "plugin": key, "args": {...}}    <- {"result": ...}
//   -> {"set": {...}}  merges into the fake application's state
//   -> {"events": true}                 <- {"events": [every host call so far]}
#include "orca_python.h"

#include <cstring>
#include <iostream>
#include <mutex>
#include <nlohmann/json.hpp>

using nlohmann::json;

static std::mutex g_mutex;
static json g_state = json::object();
static json g_events = json::array();

static json answer(const std::string &plugin, const std::string &method, const json &in) {
    if (method == "log") return true;
    if (method == "plugin.storage") return g_state["plugins"].get<std::string>() + "/" + plugin;
    if (method == "app.info") return {{"version", "2.5.4"}, {"language", "en_GB"}, {"mode", "editor"}};
    if (method == "permission.request") return g_state.value("grant", true);
    if (method == "permission.check") {
        const auto &granted = g_state["granted"][in["kind"].get<std::string>()];
        return std::find(granted.begin(), granted.end(), in["target"]) != granted.end();
    }
    if (method == "config.get")
        return {{"config", g_state["config"].value(in["capability"].get<std::string>(), "{}")}, {"version", ""}};
    if (method == "config.save") {
        g_state["config"][in["capability"].get<std::string>()] = in["config"];
        return true;
    }
    if (method == "preset.read") return g_state["presets"][in["type"].get<std::string>()];
    if (method == "preset.names") return {g_state["presets"][in["type"].get<std::string>()]["name"]};
    if (method == "preset.commit") {
        for (auto &[key, value] : in["values"].items())
            g_state["presets"][in["type"].get<std::string>()]["values"][key] = value;
        return true;
    }
    if (method == "ui.message") return "ok";
    if (method == "ui.notify" || method.rfind("window.", 0) == 0 || method == "page.post") return true;
    throw std::runtime_error("no such host function: " + method);
}

static char *host(const char *plugin, const char *method, const char *text) {
    std::lock_guard<std::mutex> lock(g_mutex);
    json out;
    try {
        json in = json::parse(text);
        g_events.push_back({{"plugin", plugin}, {"method", method}, {"args", in}});
        out["ok"] = answer(plugin, method, in);
    } catch (const std::exception &error) {
        out = {{"error", error.what()}, {"type", "RuntimeError"}};
    }
    return strdup(out.dump().c_str());
}

int main(int argc, char **argv) {
    if (argc != 7) return 2;
    orca_python_paths paths{argv[1], argv[2], argv[3], argv[4], argv[5], argv[6]};
    g_state = {{"plugins", argv[4]}, {"granted", json::object()}, {"config", json::object()}, {"presets", json::object()}};
    char *failure = orca_python_start(&paths, host);
    std::cout << json{{"started", failure ? failure : ""}}.dump() << std::endl;
    if (failure) return 1;
    for (std::string line; std::getline(std::cin, line);) {
        json in = json::parse(line);
        if (in.contains("set")) {
            std::lock_guard<std::mutex> lock(g_mutex);
            g_state.merge_patch(in["set"]);
            std::cout << "{}" << std::endl;
        } else if (in.contains("events")) {
            std::lock_guard<std::mutex> lock(g_mutex);
            std::cout << json{{"events", g_events}, {"state", g_state}}.dump() << std::endl;
        } else {
            char *result = orca_python_call(in.value("plugin", "").c_str(), in["call"].get<std::string>().c_str(),
                                            in["args"].dump().c_str());
            std::cout << json{{"result", json::parse(result)}}.dump() << std::endl;
            free(result);
        }
    }
    std::_Exit(0);
}
