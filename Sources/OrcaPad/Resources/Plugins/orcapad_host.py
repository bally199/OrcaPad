# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
"""Host of OrcaSlicer's Python plugins in OrcaPad.

Builds the `orca` module with the names, signatures and behaviour OrcaSlicer
gives it (src/slic3r/plugin, 2.5), loads plugins the way its PluginLoader
does, and passes everything that needs the application to it as JSON through
the `_orcapad` functions of orca_python.c.

What the iPad app cannot offer (the live model, the slicing pipeline, printer
agents) is missing from the module with an explanation, not half there.
"""
import enum
import importlib.machinery
import importlib.util
import itertools
import json
import re
import socket
import sys
import threading
import time
import traceback
import types
import weakref

import _orcapad

_call_app = _orcapad.call
_current_plugin = _orcapad.current_plugin
_enter = _orcapad.enter
del sys.modules["_orcapad"]


# -------------------------------------------------------- calls to the app

_ERRORS = {"ValueError": ValueError, "KeyError": KeyError, "PermissionError": PermissionError}


def _app(method, **arguments):
    answer = json.loads(_call_app(method, json.dumps(arguments)))
    if "error" in answer:
        raise _ERRORS.get(answer.get("type"), RuntimeError)(answer["error"])
    return answer.get("ok")


def _log(text):
    _app("log", text=str(text))


class _Output:
    """print() and tracebacks go to the plugin's log in the Plugins page."""

    encoding = "utf-8"
    errors = "replace"

    def __init__(self):
        self._pending = threading.local()

    def write(self, text):
        lines = (getattr(self._pending, "text", "") + text).split("\n")
        self._pending.text = lines.pop()
        for line in lines:
            if line.strip():
                _log(line)
        return len(text)

    def flush(self):
        pass

    def isatty(self):
        return False


sys.stdout = sys.stderr = _Output()


class _as_plugin:
    """Runs the block as the plugin's own code: guarded, and attributed to it."""

    def __init__(self, key):
        self.key = key

    def __enter__(self):
        self.previous = _enter(self.key, 0)

    def __exit__(self, *_):
        _enter(self.previous, 1)


# Threads belong to the plugin that starts them.
_thread_start = threading.Thread.start
_thread_bootstrap = threading.Thread._bootstrap_inner


def _start(self):
    self._orcapad_plugin = _current_plugin()
    _thread_start(self)


def _bootstrap_inner(self):
    _enter(getattr(self, "_orcapad_plugin", ""), 0)
    _thread_bootstrap(self)


# iOS takes the sockets of a suspended app. Remember who listens where, so the
# app can restart those plugins when it comes back.
_listeners = []
_socket_listen = socket.socket.listen


def _listen(self, *arguments):
    _socket_listen(self, *arguments)
    _listeners.append((_current_plugin(), weakref.ref(self), self.getsockname()))


def _dead_listeners():
    dead = set()
    for entry in list(_listeners):
        key, reference, address = entry
        listener = reference()
        if listener is None or listener.fileno() < 0:
            _listeners.remove(entry)
            continue
        try:
            with socket.create_connection((address[0].replace("0.0.0.0", "127.0.0.1"), address[1]), 1):
                pass
        except OSError:
            dead.add(key)
    return sorted(dead.intersection(_loaded))


socket.socket.listen = _listen
threading.Thread.start = _start
threading.Thread._bootstrap_inner = _bootstrap_inner


# ------------------------------------------------------- the `orca` module

def _module(name, doc, missing=""):
    module = types.ModuleType(name, doc)
    module.__path__ = []

    def lookup(attribute):
        if attribute.startswith("__"):
            raise AttributeError(attribute)
        raise AttributeError(f"{name}.{attribute} is not available in OrcaPad{missing}")

    module.__getattr__ = lookup
    sys.modules[name] = module
    return module


def _export(module, enumeration):
    setattr(module, enumeration.__name__, enumeration)
    for member in enumeration:
        setattr(module, member.name, member)


orca = _module("orca", "OrcaSlicer plugin API")
host = orca.host = _module("orca.host", "Host application API", " (yet)")
ui = host.ui = _module("orca.host.ui", "Host UI")
preset = host.preset = _module("orca.host.preset", "Preset operations")
plugin_host = host.plugin = _module("orca.host.plugin", "Plugin host API")
pages = orca.pages = _module("orca.pages", "Plugin page API")
script = orca.script = _module("orca.script", "Script Plugins API")

PluginType = enum.IntEnum("PluginType", [
    "PrinterConnection", "Pages", "Analysis", "Importer", "Exporter", "Visualization",
    "Script", "SlicingPipeline", "ResourceTexture", "Unknown"], start=0)
PluginResult = enum.IntEnum("PluginResult", ["Success", "Skipped", "RecoverableError", "FatalError"], start=0)
LifecycleEvent = enum.IntEnum("LifecycleEvent", [
    "NewProject", "ProjectOpened", "ProjectBeforeSave", "ProjectAfterSave", "ProjectClosed",
    "ProjectDirtyChanged", "SliceStarted", "SliceGeometryFinished", "GCodeExportStarted",
    "GCodeExportFinished", "SlicingJobComplete", "ObjectAdded", "ObjectDeleted",
    "ObjectTransformed", "ObjectChanged", "ObjectRenamed", "PlateCreated", "PlateDeleted",
    "PlateSelected", "PlateRenamed", "PresetSelected", "PresetSaved", "PrintStateChanged",
    "DeviceOnline", "DeviceOffline", "DeviceDiscovered", "DeviceSelected", "UploadStarted",
    "UploadFinished", "PrintJobStarted", "PrintJobFinished", "SendJobStarted",
    "SendJobFinished"], start=0)
LifecycleEvtCode = enum.IntEnum("LifecycleEvtCode", ["Ok", "Error", "Warn"], start=0)
for _enumeration in (PluginType, PluginResult, LifecycleEvent, LifecycleEvtCode):
    _export(orca, _enumeration)


class LifecycleEventContext:
    def __init__(self, **fields):
        self.name = self.msg = self.id = self.previous_name = ""
        self.device_id = self.job_id = self.source = ""
        self.code = LifecycleEvtCode.Ok
        self.index = -1
        self.dirty = False
        for name, value in fields.items():
            setattr(self, name, value)
        self.code = LifecycleEvtCode(self.code)


class PluginContext:
    orca_version = ""


class ExecutionResult:
    def __init__(self, status=PluginResult.Success, message="", data=""):
        self.status, self.message, self.data = status, message, data

    @staticmethod
    def success(message="", data=""):
        return ExecutionResult(PluginResult.Success, message, data)

    @staticmethod
    def skipped(message=""):
        return ExecutionResult(PluginResult.Skipped, message)

    @staticmethod
    def failure(status, message, data=""):
        return ExecutionResult(status, message, data)


class PythonPluginBase:
    """Base of every capability: identity, lifecycle and its own config."""

    _orcapad_key = ""
    _orcapad_name = ""

    def get_name(self):
        raise NotImplementedError("a capability needs get_name()")

    def get_type(self):
        return PluginType.Unknown

    def on_load(self):
        pass

    def on_unload(self):
        pass

    def on_cancelled(self):
        pass

    def on_lifecycle_event(self, event, context):
        pass

    def has_config_ui(self):
        return False

    def get_config_ui(self):
        return ""

    def get_default_config(self):
        return {}

    def _orcapad_identity(self):
        return {"plugin": self._orcapad_key or _current_plugin(),
                "capability": self._orcapad_name or self.get_name()}

    def get_config(self):
        return _app("config.get", **self._orcapad_identity())["config"]

    def get_config_version(self):
        return _app("config.get", **self._orcapad_identity())["version"]

    def save_config(self, config):
        try:
            json.loads(config)
        except (TypeError, ValueError):
            _log("save_config: the config is not valid JSON")
            return False
        return _app("config.save", config=config, **self._orcapad_identity())


class PagesPluginCapabilityBase(PythonPluginBase):
    def get_type(self):
        return PluginType.Pages

    def get_ui(self):
        raise NotImplementedError("a page needs get_ui()")

    def get_icon(self):
        return ""

    def on_message(self, message):
        pass

    def post_message(self, data):
        _app("page.post", data=data, **self._orcapad_identity())


class ScriptPluginCapabilityBase(PythonPluginBase):
    def get_type(self):
        return PluginType.Script

    def execute(self):
        raise NotImplementedError("a script needs execute()")


def _unsupported_base(name, kind):
    """Lets a plugin with such a capability load; the page says it is not run."""
    return type(name, (PythonPluginBase,), {
        "get_type": lambda self: kind, "_orcapad_unsupported": True})


class base:
    """Package class: decorated with @orca.plugin, registers the capabilities."""

    def register_capabilities(self):
        pass


orca.LifecycleEventContext = LifecycleEventContext
orca.PluginContext = PluginContext
orca.ExecutionResult = ExecutionResult
orca.PythonPluginBase = PythonPluginBase
orca.base = base
pages.PagesPluginCapabilityBase = PagesPluginCapabilityBase
script.ScriptPluginCapabilityBase = ScriptPluginCapabilityBase
for _name, _class, _kind in (
        ("slicing", "SlicingPipelineCapabilityBase", PluginType.SlicingPipeline),
        ("printer_agent", "PrinterAgentBase", PluginType.PrinterConnection),
        ("resource_texture", "ResourceTexturePluginCapabilityBase", PluginType.ResourceTexture)):
    _submodule = _module("orca." + _name, "Not run by OrcaPad")
    setattr(_submodule, _class, _unsupported_base(_class, _kind))
    setattr(orca, _name, _submodule)


# Registration, while a plugin's module loads.

class _Capture:
    def __init__(self, key):
        self.key = key
        self.package = None
        self.capabilities = []
        self.permissions = None


_capture = None
_dispatch_lock = threading.RLock()


def _capturing(function):
    if _capture is None or _capture.key != _current_plugin():
        raise ValueError(f"{function}() called outside plugin discovery context")
    return _capture


def plugin(package):
    capture = _capturing("plugin")
    if not (isinstance(package, type) and issubclass(package, base)):
        raise ValueError("@orca.plugin needs a class that inherits from orca.base")
    capture.package = package
    return package


def register_capability(capability):
    capture = _capturing("register_capability")
    if not (isinstance(capability, type) and issubclass(capability, PythonPluginBase)):
        raise ValueError("Registered class must inherit from a PluginCapability base")
    capture.capabilities.append(capability)


def request_permissions(fs_read=(), fs_readwrite=(), network_http=(), network_socket=(),
                        process=(), threading=False, network=()):
    capture = _capturing("request_permissions")
    lists = {"fs_read": fs_read, "fs_readwrite": fs_readwrite, "network_http": network_http,
             "network_socket": network_socket, "process": process, "network": network}
    for name, targets in lists.items():
        if isinstance(targets, str) or any(not isinstance(t, str) or not t for t in targets):
            raise ValueError(f"request_permissions({name}=...) needs a list of non-empty strings")
    hosts = []
    for target in (*network_http, *network_socket, *network):
        found = (re.match(r"\w+://\[?([^/\]:]+(?::[^/\]]*:[^/\]]*)?)", target)
                 or re.match(r"\(?'?([^',:)]+)", target))
        if found:
            hosts.append(found[1])
    capture.permissions = {
        "files": [*fs_read, *fs_readwrite], "processes": list(process),
        "network": list(dict.fromkeys(hosts)), "threads": bool(threading)}


orca.plugin = plugin
orca.register_capability = register_capability
orca.request_permissions = request_permissions


# orca.host

def _storage():
    key = _current_plugin()
    if not key:
        raise RuntimeError("plugin.storage() must be called from a plugin callback")
    return _app("plugin.storage")


plugin_host.storage = _storage
host.app_info = lambda: _app("app.info")
host.app_language = lambda: _app("app.info")["language"]
host.gl_info = lambda: None
host.selected_printer = lambda: None

PresetType = enum.IntEnum("PresetType", [
    "Invalid", "Print", "SlaPrint", "Filament", "SlaMaterial", "Printer", "PhysicalPrinter",
    "Plate", "Model"], start=0)
host.PresetType = PresetType


class Preset:
    """One preset as it is now; unlike desktop's it does not follow changes."""

    def __init__(self, record):
        self._values = record["values"]
        self.type = PresetType[record["type"]]
        self.name = record["name"]
        self.alias = record.get("alias") or self.name
        self.file = ""
        self.is_system = record.get("system", False)
        self.is_dirty = record.get("dirty", False)
        self.is_default = self.is_external = self.is_project_embedded = False
        self.is_visible = self.is_compatible = True
        self.bundle_id = ""

    def is_user(self):
        return not self.is_system

    def is_from_bundle(self):
        return False

    def label(self, no_alias=False):
        return ("* " if self.is_dirty else "") + (self.name if no_alias else self.alias)

    def config_keys(self):
        return list(self._values)

    def config_value(self, key):
        return self._values.get(key)


class PresetCollection:
    def __init__(self, kind):
        self._kind = kind

    def _read(self, state):
        return Preset(_app("preset.read", type=self._kind, state=state))

    def edited_preset(self):
        return self._read("edited")

    def selected_preset(self):
        return self._read("selected")

    def selected_preset_name(self):
        return self._read("selected").name

    def preset_names(self):
        return _app("preset.names", type=self._kind)

    def size(self):
        return len(self.preset_names())

    def find_preset(self, name):
        for state in ("edited", "selected"):
            found = self._read(state)
            if found.name == name:
                return found
        if name in self.preset_names():
            raise RuntimeError("OrcaPad reads the values of the selected preset only")
        return None

    get_edited_preset = edited_preset
    get_selected_preset = selected_preset
    get_selected_preset_name = selected_preset_name


class PresetBundle:
    prints = PresetCollection("Print")
    printers = PresetCollection("Printer")
    filaments = PresetCollection("Filament")

    def current_printer_preset(self):
        return self.printers.edited_preset()

    def current_process_preset(self):
        return self.prints.edited_preset()

    def current_filament_presets(self):
        return [self.filaments.edited_preset()]

    def current_filament_preset_names(self):
        return _app("preset.filament_slots")

    def _full(self):
        values = {}
        for collection in (self.prints, self.filaments, self.printers):
            values.update(collection.edited_preset()._values)
        return values

    def full_config_keys(self):
        return list(self._full())

    def full_config_value(self, key):
        return self._full().get(key)

    current_print_preset = current_process_preset


_bundle = PresetBundle()
host.Preset, host.PresetCollection, host.PresetBundle = Preset, PresetCollection, PresetBundle
host.preset_bundle = lambda: _bundle
_CATEGORIES = {"Print": "process", "Filament": "filament", "Printer": "printer"}


class PresetUpdateResult:
    def __init__(self, transaction, keys, dirty):
        self.type, self.target_name = transaction.type, transaction.target_name
        self.category, self.slot_number = transaction.category, transaction.slot_number
        self.selection_changed = self.slot_assignment_changed = False
        self.shared_slots = []
        self.keys, self.dirty = keys, dirty

    def __repr__(self):
        return f'<PresetUpdateResult {self.category} "{self.target_name}" keys={len(self.keys)}>'


class PresetTransaction:
    def __init__(self, kind, slot_number=-1):
        self._kind = kind
        self._staged = {}
        self._open = True
        self.type = PresetType[kind]
        self.category = _CATEGORIES[kind]
        self.target_name = PresetCollection(kind).edited_preset().name
        self.selection_changed = False
        self.slot_number = slot_number

    @property
    def staged_keys(self):
        return list(self._staged)

    def set(self, key, value):
        if not self._open:
            raise RuntimeError("the transaction is closed")
        if key in self._staged:
            raise ValueError(f"{key} is already staged")
        self._staged[key] = str(value)

    def commit(self):
        if not self._open:
            raise RuntimeError("the transaction is closed")
        self._open = False
        dirty = _app("preset.commit", type=self._kind, target=self.target_name, values=self._staged)
        return PresetUpdateResult(self, list(self._staged), dirty)


class PresetEditor:
    def __init__(self, kind):
        self._kind = kind
        self.type = PresetType[kind]

    def begin_update(self, *arguments, preset_name="", slot_number=None):
        slot = -1
        arguments = list(arguments)
        if self._kind == "Filament":
            slot = arguments.pop(0) if arguments else slot_number
            if slot not in (None, 1):
                raise ValueError("OrcaPad edits the filament of slot 1 only")
            slot = 1
        name = arguments[0] if arguments else preset_name
        transaction = PresetTransaction(self._kind, slot)
        if name and name != transaction.target_name:
            raise ValueError("OrcaPad edits the active preset only")
        return transaction

    def update(self, *arguments):
        *slot, key, value = arguments
        transaction = self.begin_update(*slot)
        transaction.set(key, value)
        transaction.commit()


preset.PresetTransaction, preset.PresetUpdateResult = PresetTransaction, PresetUpdateResult
preset.PresetEditor = PresetEditor
preset.process, preset.printer = PresetEditor("Print"), PresetEditor("Printer")
preset.filament = PresetEditor("Filament")


# orca.host.ui

NotificationLevel = enum.IntEnum("NotificationLevel", [
    "ProgressBarNotificationLevel", "HintNotificationLevel", "RegularNotificationLevel",
    "PrintInfoNotificationLevel", "PrintInfoShortNotificationLevel", "ImportantNotificationLevel",
    "WarningNotificationLevel", "SeriousWarningNotificationLevel", "ErrorNotificationLevel"], start=1)
_export(ui, NotificationLevel)
ui.WINDOW_MODELESS, ui.WINDOW_MODAL = 0, 1
ui.PD_APP_MODAL, ui.PD_AUTO_HIDE, ui.PD_CAN_ABORT, ui.PD_CAN_SKIP = 2, 4, 1, 128
ui.PD_ELAPSED_TIME, ui.PD_ESTIMATED_TIME, ui.PD_REMAINING_TIME = 8, 16, 64

_ids = itertools.count(1)
_windows = {}
_actions = {}


class UiWindow:
    def __init__(self, on_message, on_close, on_submit):
        self.id = next(_ids)
        self._plugin = _current_plugin()
        self._handlers = {"message": on_message, "close": on_close, "submit": on_submit}

    def is_open(self):
        return self.id in _windows

    def post(self, data):
        _app("window.post", id=self.id, data=data)

    def close(self):
        if self.is_open():
            _app("window.close", id=self.id)


def create_window(html, title="OrcaSlicer", width=820, height=600, on_message=None,
                  on_close=None, style=0, on_submit=None):
    window = UiWindow(on_message, on_close, on_submit)
    _windows[window.id] = window
    try:
        _app("window.open", id=window.id, html=html, title=title, width=width, height=height)
    except BaseException:
        _windows.pop(window.id, None)
        raise
    return window


def push_notification(notification_level, text, hyper_text="", on_click=None):
    action = 0
    if on_click is not None:
        action = next(_ids)
        _actions[action] = (_current_plugin(), on_click)
        for old in list(_actions)[:-64]:
            del _actions[old]
    _app("ui.notify", level=int(notification_level), text=text, action_title=hyper_text, action=action)


def message(text, title="OrcaSlicer", buttons="ok", icon="info"):
    if buttons not in ("ok", "ok_cancel", "yes_no", "yes_no_cancel"):
        raise ValueError(f"unknown buttons: {buttons}")
    return _app("ui.message", text=text, title=title, buttons=buttons, icon=icon)


ui.UiWindow, ui.create_window = UiWindow, create_window
ui.push_notification, ui.message = push_notification, message


# ---------------------------------------------------------------- plugins

class _Loaded:
    def __init__(self, key, module):
        self.key, self.module, self.capabilities = key, module, {}


_loaded = {}

# Modules most plugins want: imported (and compiled) once, by the host.
for _name in ("base64 contextlib datetime functools hashlib html http.client http.server ipaddress "
              "math os pathlib queue random secrets select shutil socket socketserver string struct "
              "subprocess tempfile urllib.parse urllib.request uuid xml.etree.ElementTree zipfile").split():
    try:
        __import__(_name)
    except ImportError as _error:
        _log(f"{_name}: {_error}")


def _load(key, path):
    global _capture
    if key in _loaded:
        _unload(key)
    name = "orca_plugin_" + re.sub(r"\W", "_", key)
    loader = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_file_location(name, path, loader=loader)
    module = importlib.util.module_from_spec(spec)
    code = loader.get_code(name)
    capture = _capture = _Capture(key)
    record = _Loaded(key, module)
    sys.modules[name] = module
    try:
        with _as_plugin(key):
            exec(code, module.__dict__)
            if capture.package is None:
                raise RuntimeError("Plugin did not register a package class; decorate it with @orca.plugin")
            capture.package().register_capabilities()
        if capture.permissions is not None:
            if capture.permissions["files"] or capture.permissions["processes"]:
                raise PermissionError(
                    "the plugin needs files outside its own folder or other programs, "
                    "which iPadOS does not give it")
            if not _app("permission.request", plugin=key, **capture.permissions):
                raise PermissionError("Plugin permission request denied")
        for capability in capture.capabilities:
            with _as_plugin(key):
                instance = capability()
                label = instance.get_name()
                kind = PluginType(instance.get_type())
            if ";" in label:
                raise ValueError(f"Capability name must not contain ';': {label}")
            instance._orcapad_key, instance._orcapad_name = key, label
            record.capabilities[label] = instance
        for instance in record.capabilities.values():
            if not getattr(instance, "_orcapad_unsupported", False):
                with _as_plugin(key):
                    instance.on_load()
    except BaseException:
        _loaded[key] = record
        _unload(key)
        raise
    finally:
        _capture = None
    _loaded[key] = record
    return [_describe(instance) for instance in record.capabilities.values()]


def _describe(instance):
    unsupported = getattr(instance, "_orcapad_unsupported", False)
    with _as_plugin(instance._orcapad_key):
        return {"name": instance._orcapad_name, "type": PluginType(instance.get_type()).name,
                "supported": not unsupported,
                "config_ui": bool(not unsupported and instance.has_config_ui())}


def _unload(key):
    record = _loaded.pop(key, None)
    if record is None:
        return
    for window in [w for w in _windows.values() if w._plugin == key]:
        _windows.pop(window.id, None)
        _app("window.close", id=window.id)
    for action in [a for a, (owner, _) in _actions.items() if owner == key]:
        del _actions[action]
    for instance in record.capabilities.values():
        try:
            with _as_plugin(key):
                instance.on_unload()
        except Exception:
            _report(key)
    sys.modules.pop(record.module.__name__, None)


def _report(key):
    """The current exception, in the plugin's log."""
    with _as_plugin(key):
        traceback.print_exc()


def _capability(key, name):
    record = _loaded.get(key)
    if record is None or name not in record.capabilities:
        raise RuntimeError(f"{key} is not running")
    return record.capabilities[name]


# ------------------------------------------------------ calls from the app

def _execute(key, capability):
    instance = _capability(key, capability)
    with _as_plugin(key):
        result = instance.execute()
    if not isinstance(result, ExecutionResult):
        result = ExecutionResult.success()
    return {"status": PluginResult(result.status).name, "message": str(result.message or "")}


def _page(key, capability):
    instance = _capability(key, capability)
    with _as_plugin(key):
        return {"html": instance.get_ui(), "icon": instance.get_icon() or ""}


def _page_message(key, capability, data):
    instance = _capability(key, capability)
    with _as_plugin(key):
        instance.on_message(json.dumps(data))


def _config_ui(key, capability):
    instance = _capability(key, capability)
    with _as_plugin(key):
        return instance.get_config_ui()


def _default_config(key, capability):
    instance = _capability(key, capability)
    with _as_plugin(key):
        return json.dumps(instance.get_default_config())


def _lifecycle(event, context):
    for key, record in list(_loaded.items()):
        for instance in list(record.capabilities.values()):
            try:
                with _as_plugin(key):
                    instance.on_lifecycle_event(LifecycleEvent[event], LifecycleEventContext(**context))
            except Exception:
                _report(key)


def _window_event(id, event, data=None):
    window = _windows.pop(id, None) if event == "close" else _windows.get(id)
    handler = window and window._handlers.get(event)
    if handler is not None:
        with _as_plugin(window._plugin):
            handler() if event == "close" else handler(data)


def _notification_action(id):
    owner, action = _actions.pop(id, (None, None))
    if action is None:
        return True
    with _as_plugin(owner):
        result = action()
    return result is None or bool(result)


def _bambu(**values):
    """The app's own use of this Python, no plugin's (bambu_lan.py)."""
    import bambu_lan
    try:
        return bambu_lan.run(**values)
    except bambu_lan.PrinterError as error:
        return {"problem": str(error)}


_FUNCTIONS = {
    "bambu": _bambu,
    "load": _load, "unload": _unload, "execute": _execute, "page": _page,
    "page_message": _page_message, "config_ui": _config_ui, "default_config": _default_config,
    "lifecycle": _lifecycle, "window_event": _window_event,
    "notification_action": _notification_action, "dead_listeners": _dead_listeners,
    "version": lambda: sys.version.split()[0],
}


def dispatch(function, arguments):
    values = json.loads(arguments)
    try:
        return json.dumps({"ok": _FUNCTIONS[function](**values)})
    except BaseException as error:
        _report(values.get("key", ""))
        return json.dumps({"type": type(error).__name__, "error": str(error) or type(error).__name__})
