// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

#include "orca_python.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// ---------------------------------------------------------------- CPython
// The few functions used, by hand: all are in the stable ABI or have kept
// their signature for as long as they exist.

typedef struct _object PyObject;
typedef PyObject *(*py_function)(PyObject *, PyObject *);
typedef struct {
    const char *name;
    py_function function;
    int flags;
    const char *doc;
} py_method;
#define PY_VARARGS 1

#define PYTHON_API(X)                                                          \
    X(void, Py_InitializeEx, (int))                                            \
    X(void *, PyEval_SaveThread, (void))                                       \
    X(void, PyEval_RestoreThread, (void *))                                    \
    X(int, PyGILState_Ensure, (void))                                          \
    X(void, PyGILState_Release, (int))                                         \
    X(int, PySys_AddAuditHook, (int (*)(const char *, PyObject *, void *), void *)) \
    X(PyObject *, PyImport_AddModule, (const char *))                          \
    X(PyObject *, PyImport_ImportModule, (const char *))                       \
    X(PyObject *, PyCFunction_NewEx, (py_method *, PyObject *, PyObject *))    \
    X(int, PyObject_SetAttrString, (PyObject *, const char *, PyObject *))     \
    X(PyObject *, PyObject_CallMethod, (PyObject *, const char *, const char *, ...)) \
    X(PyObject *, PyObject_Str, (PyObject *))                                  \
    X(int, PyArg_ParseTuple, (PyObject *, const char *, ...))                  \
    X(PyObject *, PyUnicode_FromString, (const char *))                        \
    X(const char *, PyUnicode_AsUTF8AndSize, (PyObject *, long *))             \
    X(PyObject *, PySequence_GetItem, (PyObject *, long))                      \
    X(long, PySequence_Size, (PyObject *))                                     \
    X(int, PySequence_Check, (PyObject *))                                     \
    X(long, PyLong_AsLong, (PyObject *))                                       \
    X(int, PyBytes_AsStringAndSize, (PyObject *, char **, long *))             \
    X(PyObject *, PyErr_Occurred, (void))                                      \
    X(void, PyErr_Clear, (void))                                               \
    X(void, PyErr_SetString, (PyObject *, const char *))                       \
    X(PyObject *, PyErr_GetRaisedException, (void))                            \
    X(void, Py_DecRef, (PyObject *))

static struct {
#define FIELD(result, name, args) result (*name) args;
    PYTHON_API(FIELD)
#undef FIELD
    PyObject **PyExc_PermissionError;
    PyObject **PyExc_RuntimeError;
    PyObject **PyExc_ValueError;
} py;

// ------------------------------------------------------------------ state

static opy_host g_host;
static bool g_started;
static char g_home[PATH_MAX];
static char g_modules[PATH_MAX];
static char g_plugins[PATH_MAX];
static char g_temporary[PATH_MAX];

#define KEY_MAX 256
// The plugin whose code this thread runs; Python threads inherit it from the
// thread that made them (orcapad_host does that). Without one, every guarded
// operation is refused.
static _Thread_local char t_plugin[KEY_MAX];
// Inside the host's own Python code, which may do as it likes.
static _Thread_local int t_host;

static char *copy_text(const char *text) {
    char *copy = strdup(text ? text : "");
    return copy;
}

static char *quoted_error(const char *type, const char *text) {
    size_t length = strlen(text);
    char *json = malloc(length * 6 + strlen(type) + 40);
    if (!json) return NULL;
    char *out = json + sprintf(json, "{\"type\":\"%s\",\"error\":\"", type);
    for (const unsigned char *c = (const unsigned char *)text; *c; ++c) {
        if (*c == '"' || *c == '\\') { *out++ = '\\'; *out++ = (char)*c; }
        else if (*c < 0x20) out += sprintf(out, "\\u%04x", *c);
        else *out++ = (char)*c;
    }
    strcpy(out, "\"}");
    return json;
}

// ------------------------------------------------------------ permissions

// `path` with every link in it resolved. A file that does not exist yet is
// judged by its directory. False when it cannot be told.
static bool resolve(const char *path, char out[PATH_MAX]) {
    if (realpath(path, out)) return true;
    // A link to nowhere: writing would create its target.
    struct stat info;
    if (lstat(path, &info) == 0) return false;
    char parent[PATH_MAX];
    if (strlen(path) >= sizeof(parent)) return false;
    strcpy(parent, path);
    size_t length = strlen(parent);
    while (length > 1 && parent[length - 1] == '/') parent[--length] = 0;
    char *slash = strrchr(parent, '/');
    const char *name = slash ? slash + 1 : parent;
    if (!*name || !strcmp(name, "..") || !strcmp(name, ".")) return false;
    char directory[PATH_MAX];
    if (!slash) strcpy(directory, ".");
    else if (slash == parent) strcpy(directory, "/");
    else { memcpy(directory, parent, (size_t)(slash - parent)); directory[slash - parent] = 0; }
    char base[PATH_MAX];
    if (!resolve(directory, base)) return false;
    return snprintf(out, PATH_MAX, "%s/%s", strcmp(base, "/") ? base : "", name) < PATH_MAX;
}

static bool inside(const char *path, const char *root) {
    size_t length = strlen(root);
    if (!length || strncmp(path, root, length)) return false;
    return path[length] == 0 || path[length] == '/';
}

static bool path_allowed(const char *path, bool write) {
    if (!strcmp(path, "/dev/null") || !strcmp(path, "/dev/urandom")) return true;
    char real[PATH_MAX];
    if (!resolve(path, real)) {
        // Asking about something that is not there gives nothing away.
        return !write;
    }
    if (inside(real, g_temporary)) return true;
    if (!write && (inside(real, g_home) || inside(real, g_modules))) return true;
    char own[PATH_MAX];
    if (!t_plugin[0] || snprintf(own, sizeof(own), "%s/%s", g_plugins, t_plugin) >= (int)sizeof(own))
        return false;
    return inside(real, own);
}

static int refuse(const char *event, const char *what) {
    char message[PATH_MAX + 128];
    snprintf(message, sizeof(message), "OrcaPad does not let plugins do this: %s%s%s",
             event, what && *what ? " " : "", what ? what : "");
    py.PyErr_SetString(*py.PyExc_PermissionError, message);
    return -1;
}

// Asks the app, which answers from the plugin's saved grants or shows a
// prompt. The interpreter runs on meanwhile.
static bool ask(const char *kind, const char *target) {
    char json[1200];
    int used = snprintf(json, sizeof(json), "{\"kind\":\"%s\",\"target\":\"", kind);
    for (const unsigned char *c = (const unsigned char *)target; *c && used < 1100; ++c) {
        if (*c == '"' || *c == '\\') json[used++] = '\\';
        if (*c >= 0x20) json[used++] = (char)*c;
    }
    strcpy(json + used, "\"}");
    char plugin[KEY_MAX];
    strcpy(plugin, t_plugin);
    void *state = py.PyEval_SaveThread();
    char *answer = g_host(plugin, "permission.check", json);
    py.PyEval_RestoreThread(state);
    bool granted = answer && !strcmp(answer, "{\"ok\":true}");
    free(answer);
    return granted;
}

static PyObject *item(PyObject *tuple, long index) {
    PyObject *value = py.PySequence_GetItem(tuple, index);
    if (!value) py.PyErr_Clear();
    return value;
}

// Reads a str or bytes path. Anything else (an open file's number) is empty.
static bool path_text(PyObject *value, char out[PATH_MAX]) {
    out[0] = 0;
    if (!value) return false;
    long length = 0;
    const char *text = py.PyUnicode_AsUTF8AndSize(value, &length);
    if (!text) {
        py.PyErr_Clear();
        char *bytes = NULL;
        if (py.PyBytes_AsStringAndSize(value, &bytes, &length) < 0) {
            py.PyErr_Clear();
            return false;
        }
        text = bytes;
    }
    if (length >= PATH_MAX || (long)strlen(text) != length) return false;
    strcpy(out, text);
    return true;
}

static int check_path(const char *event, PyObject *args, long index, bool write) {
    PyObject *value = item(args, index);
    char path[PATH_MAX];
    bool named = path_text(value, path);
    if (value) py.Py_DecRef(value);
    if (!named) return 0; // an open file's number, or None for "here"
    return path_allowed(path, write) ? 0 : refuse(event, path);
}

static int check_address(const char *event, PyObject *args) {
    PyObject *address = item(args, 1);
    char host[PATH_MAX] = "";
    bool named = false;
    if (address) {
        if (py.PySequence_Check(address) && py.PySequence_Size(address) >= 2) {
            PyObject *first = item(address, 0);
            named = path_text(first, host);
            if (first) py.Py_DecRef(first);
        }
        py.PyErr_Clear();
        py.Py_DecRef(address);
    }
    if (!named) return refuse(event, "(not an internet address)");
    if (!strncmp(host, "127.", 4) || !strcmp(host, "::1") || !strcmp(host, "localhost")) return 0;
    if (!strcmp(event, "socket.bind")) {
        // An ephemeral local port for a client, or a server for the network.
        return ask("listen", *host ? host : "0.0.0.0") ? 0 : refuse(event, host);
    }
    return ask("network", host) ? 0 : refuse(event, host);
}

static bool starts(const char *text, const char *prefix) {
    return !strncmp(text, prefix, strlen(prefix));
}

static int audit(const char *event, PyObject *args, void *context) {
    (void)context;
    if (t_host) return 0;
    if (!strcmp(event, "open")) {
        bool write = false;
        PyObject *mode = item(args, 1);
        char text[PATH_MAX];
        if (path_text(mode, text)) {
            write = strpbrk(text, "wax+") != NULL;
        } else {
            PyObject *flags = item(args, 2);
            if (flags) {
                long bits = py.PyLong_AsLong(flags);
                if (py.PyErr_Occurred()) { py.PyErr_Clear(); bits = O_RDWR; }
                write = (bits & (O_WRONLY | O_RDWR | O_CREAT | O_TRUNC | O_APPEND)) != 0;
                py.Py_DecRef(flags);
            }
        }
        if (mode) py.Py_DecRef(mode);
        return check_path(event, args, 0, write);
    }
    if (starts(event, "socket.")) {
        if (!strcmp(event, "socket.connect") || !strcmp(event, "socket.bind") ||
            !strcmp(event, "socket.sendto"))
            return check_address(event, args);
        if (!strcmp(event, "socket.sendmsg")) {
            // The address may be None: a connected socket was checked before.
            PyObject *address = item(args, 1);
            bool connected = address && !py.PySequence_Check(address);
            if (address) py.Py_DecRef(address);
            return connected ? 0 : check_address(event, args);
        }
        return 0;
    }
    if (!strcmp(event, "os.listdir") || !strcmp(event, "os.scandir"))
        return check_path(event, args, 0, false);
    if (!strcmp(event, "os.rename") || !strcmp(event, "os.link") || !strcmp(event, "os.symlink")) {
        int first = check_path(event, args, 0, true);
        return first ? first : check_path(event, args, 1, true);
    }
    if (!strcmp(event, "os.remove") || !strcmp(event, "os.mkdir") || !strcmp(event, "os.rmdir") ||
        !strcmp(event, "os.chmod") || !strcmp(event, "os.chown") || !strcmp(event, "os.truncate") ||
        !strcmp(event, "os.utime") || !strcmp(event, "os.chflags") ||
        !strcmp(event, "os.setxattr") || !strcmp(event, "os.removexattr") ||
        !strcmp(event, "sqlite3.connect"))
        return check_path(event, args, 0, true);
    if (!strcmp(event, "_thread.start_new_thread") || !strcmp(event, "_thread.start_joinable_thread"))
        return ask("threads", "") ? 0 : refuse(event, "");
    if (starts(event, "subprocess.") || starts(event, "os.exec") || starts(event, "os.fork") ||
        !strcmp(event, "os.system") || !strcmp(event, "os.posix_spawn") || starts(event, "pty.") ||
        starts(event, "ctypes.") || !strcmp(event, "os.chdir") || !strcmp(event, "os.kill") ||
        !strcmp(event, "signal.pthread_kill") || !strcmp(event, "mmap.__new__") ||
        !strcmp(event, "fcntl.ioctl"))
        return refuse(event, "");
    return 0;
}

// ------------------------------------------------- the _orcapad functions

static PyObject *host_call(PyObject *self, PyObject *args) {
    (void)self;
    const char *method = NULL, *json = NULL;
    if (!py.PyArg_ParseTuple(args, "ss", &method, &json)) return NULL;
    char *method_copy = strdup(method), *json_copy = strdup(json);
    char plugin[KEY_MAX];
    strcpy(plugin, t_plugin);
    void *state = py.PyEval_SaveThread();
    char *answer = g_host(plugin, method_copy, json_copy);
    py.PyEval_RestoreThread(state);
    free(method_copy);
    free(json_copy);
    PyObject *result = py.PyUnicode_FromString(answer ? answer : "{\"error\":\"no answer\"}");
    free(answer);
    return result;
}

static PyObject *current_plugin(PyObject *self, PyObject *args) {
    (void)self;
    if (!py.PyArg_ParseTuple(args, "")) return NULL;
    return py.PyUnicode_FromString(t_plugin);
}

// Only orcapad_host holds this one (it leaves no module behind): a thread
// takes on the plugin that made it, or the host's own code steps in and out.
static PyObject *enter(PyObject *self, PyObject *args) {
    (void)self;
    const char *key = NULL;
    int host = 0;
    if (!py.PyArg_ParseTuple(args, "si", &key, &host)) return NULL;
    if (strlen(key) >= KEY_MAX) {
        py.PyErr_SetString(*py.PyExc_ValueError, "plugin name is too long");
        return NULL;
    }
    char previous[KEY_MAX];
    strcpy(previous, t_plugin);
    strcpy(t_plugin, key);
    t_host = host;
    return py.PyUnicode_FromString(previous);
}

static py_method g_methods[] = {
    {"call", host_call, PY_VARARGS, NULL},
    {"current_plugin", current_plugin, PY_VARARGS, NULL},
    {"enter", enter, PY_VARARGS, NULL},
};

// --------------------------------------------------------------- app side

// The pending exception as text, cleared.
static char *take_exception(void) {
    PyObject *error = py.PyErr_GetRaisedException();
    if (!error) return copy_text("unknown Python error");
    PyObject *text = py.PyObject_Str(error);
    const char *utf8 = text ? py.PyUnicode_AsUTF8AndSize(text, NULL) : NULL;
    char *copy = copy_text(utf8 && *utf8 ? utf8 : "unnamed Python error");
    if (text) py.Py_DecRef(text);
    py.PyErr_Clear();
    py.Py_DecRef(error);
    return copy;
}

static bool canonical(const char *path, char out[PATH_MAX]) {
    if (!path || !*path) { out[0] = 0; return true; }
    return realpath(path, out) != NULL;
}

char *opy_start(const opy_paths *paths, opy_host host) {
    if (g_started) return NULL;
    if (!canonical(paths->home, g_home) || !canonical(paths->modules, g_modules) ||
        !canonical(paths->plugins, g_plugins) || !canonical(paths->temporary, g_temporary))
        return copy_text("a plugin folder is missing");
    void *library = dlopen(paths->library, RTLD_NOW | RTLD_GLOBAL);
    if (!library) return copy_text(dlerror());
#define LOAD(result, name, args)                                               \
    *(void **)&py.name = dlsym(library, #name);
    PYTHON_API(LOAD)
#undef LOAD
    py.PyExc_PermissionError = dlsym(library, "PyExc_PermissionError");
    py.PyExc_RuntimeError = dlsym(library, "PyExc_RuntimeError");
    py.PyExc_ValueError = dlsym(library, "PyExc_ValueError");
    if (!py.Py_InitializeEx || !py.PyErr_GetRaisedException || !py.PySys_AddAuditHook ||
        !py.PyExc_PermissionError)
        return copy_text("this Python is too old: 3.12 or later is needed");

    setenv("PYTHONHOME", paths->home, 1);
    setenv("PYTHONPATH", paths->modules, 1);
    setenv("PYTHONUTF8", "1", 1);
    setenv("PYTHONNOUSERSITE", "1", 1);
    setenv("PYTHONUNBUFFERED", "1", 1);
    if (paths->cache && *paths->cache) setenv("PYTHONPYCACHEPREFIX", paths->cache, 1);
    else setenv("PYTHONDONTWRITEBYTECODE", "1", 1);
    if (*g_temporary) setenv("TMPDIR", g_temporary, 1);

    g_host = host;
    t_host = 1;
    // Py_InitializeEx(0) leaves every signal alone, also the one Python
    // normally ignores: without this, a page that closes its connection while
    // a plugin answers it ends the whole app, without a crash report.
    signal(SIGPIPE, SIG_IGN);
    py.Py_InitializeEx(0);
    char *failure = NULL;
    PyObject *module = py.PyImport_AddModule("_orcapad");
    for (size_t i = 0; module && i < sizeof(g_methods) / sizeof(*g_methods); ++i) {
        PyObject *function = py.PyCFunction_NewEx(&g_methods[i], NULL, NULL);
        if (!function || py.PyObject_SetAttrString(module, g_methods[i].name, function) < 0) module = NULL;
        if (function) py.Py_DecRef(function);
    }
    PyObject *started = module ? py.PyImport_ImportModule("orcapad_host") : NULL;
    if (!started) failure = take_exception();
    else py.Py_DecRef(started);
    if (!failure && py.PySys_AddAuditHook(audit, NULL) < 0) failure = take_exception();
    t_host = 0;
    py.PyEval_SaveThread();
    if (!failure) g_started = true;
    return failure;
}

char *opy_call(const char *plugin, const char *function, const char *json) {
    if (!g_started) return quoted_error("RuntimeError", "Python is not running");
    if (strlen(plugin) >= KEY_MAX) return quoted_error("ValueError", "plugin name is too long");
    char previous[KEY_MAX];
    strcpy(previous, t_plugin);
    int previous_host = t_host;
    int state = py.PyGILState_Ensure();
    // orcapad_host starts as the host and enters the plugin around its code.
    strcpy(t_plugin, plugin);
    t_host = 1;
    char *result = NULL;
    PyObject *module = py.PyImport_ImportModule("orcapad_host");
    PyObject *answer = module ? py.PyObject_CallMethod(module, "dispatch", "ss", function, json) : NULL;
    const char *text = answer ? py.PyUnicode_AsUTF8AndSize(answer, NULL) : NULL;
    if (text) {
        result = copy_text(text);
    } else {
        char *message = take_exception();
        result = quoted_error("RuntimeError", message ? message : "");
        free(message);
    }
    if (answer) py.Py_DecRef(answer);
    if (module) py.Py_DecRef(module);
    strcpy(t_plugin, previous);
    t_host = previous_host;
    py.PyGILState_Release(state);
    return result;
}
