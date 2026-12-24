// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors
//
// Runs OrcaSlicer's Python plugins. CPython is loaded at run time from a
// framework inside the app, so nothing here is linked against it: an app
// built without the framework simply has no plugins.
//
// One call crosses in each direction, with JSON text both ways:
//   app    -> orca_python_call()  -> orcapad_host.dispatch() in Python
//   Python -> _orcapad.call()     -> the host callback given at start
// Neither may be used on the main thread: both can wait for the other side.
#ifndef ORCA_PYTHON_H
#define ORCA_PYTHON_H

#ifdef __cplusplus
extern "C" {
#endif

// Answers a call from Python. `plugin` is the plugin that is running ("" for
// the host's own code). Returns malloc'ed JSON: {"ok": value} or
// {"error": text, "type": exception name}. Called without the GIL, from any
// thread.
typedef char *(*orca_python_host)(const char *plugin, const char *method, const char *json);

typedef struct {
    const char *library;     // path of the Python library
    const char *home;        // directory that holds lib/python3.x
    const char *modules;     // directory of orcapad_host.py and orca/
    const char *plugins;     // plugins live in <plugins>/<key>/
    const char *cache;       // compiled modules, may be NULL
    const char *temporary;   // scratch directory plugins may use
} orca_python_paths;

// Starts the interpreter, once per process. Returns NULL, or a malloc'ed
// message.
char *orca_python_start(const orca_python_paths *paths, orca_python_host host);

// Calls orcapad_host.dispatch(function, json) as `plugin` and returns its
// result: malloc'ed JSON in the form described above.
char *orca_python_call(const char *plugin, const char *function, const char *json);

#ifdef __cplusplus
}
#endif
#endif
