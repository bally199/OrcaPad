#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
"""Tests the plugin host on Linux: the guard with a hostile plugin, and the
published FlashForge Device Tab against a simulated Creator 5 Pro.

    run.py <harness> <libpython3.x.so> <python home> [flashforge_device_tab.py]
"""
import http.server
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
MODULES = os.path.join(HERE, "../../../Sources/OrcaPad/Resources/Plugins")
harness, library, home = sys.argv[1:4]
flashforge = sys.argv[4] if len(sys.argv) > 4 else None
root = tempfile.mkdtemp(prefix="orcapad-plugins-")
failures = []


def check(condition, text):
    print(("ok    " if condition else "FAIL  ") + text)
    if not condition:
        failures.append(text)


class App:
    def __init__(self):
        for name in ("plugins", "cache", "tmp"):
            os.makedirs(os.path.join(root, name), exist_ok=True)
        self.process = subprocess.Popen(
            [harness, library, home, MODULES, *(os.path.join(root, n) for n in ("plugins", "cache", "tmp"))],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.lock = threading.Lock()
        started = json.loads(self.process.stdout.readline())
        assert not started["started"], started

    def send(self, **message):
        with self.lock:
            self.process.stdin.write(json.dumps(message) + "\n")
            self.process.stdin.flush()
            return json.loads(self.process.stdout.readline())

    def call(self, function, plugin="", **arguments):
        return self.send(call=function, plugin=plugin, args=arguments)["result"]

    def install(self, key, text):
        folder = os.path.join(root, "plugins", key)
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, key + ".py")
        with open(path, "w", encoding="utf-8") as file:
            file.write(text)
        return path

    def events(self, method):
        return [e for e in self.send(events=True)["events"] if e["method"] == method]


app = App()
print("python", app.call("version")["ok"])
# A private address of this machine that is not loopback, so that the guard
# has something to ask about: `ip addr add 10.77.0.5/32 dev lo`.
address = "10.77.0.5"

# ------------------------------------------------------------ the guard
outside = os.path.join(root, "secret.txt")
with open(outside, "w") as file:
    file.write("token")
os.makedirs(os.path.join(root, "plugins", "other"), exist_ok=True)
probe = app.install("probe", f'''
import orca, os, socket, subprocess, sys, threading, _thread, time
def attempt(action):
    try:
        action()
        return "allowed"
    except PermissionError:
        return "refused"
    except Exception as error:
        return type(error).__name__ + ": " + str(error)
def link():
    os.symlink({outside!r}, os.path.join(orca.host.plugin.storage(), "link"))
def raw_thread():
    result = []
    _thread.start_new_thread(lambda: result.append(attempt(lambda: open({outside!r}))), ())
    time.sleep(0.3)
    if result != ["refused"]: raise RuntimeError(result)
def child():
    result = []
    t = threading.Thread(target=lambda: result.append(attempt(lambda: open({outside!r})))); t.start(); t.join()
    if result != ["refused"]: raise RuntimeError(result)
def closed_pipe():
    # a page that went away while its answer was being written
    server = socket.socket(); server.bind(("127.0.0.1", 0)); server.listen()
    client = socket.create_connection(server.getsockname())
    served, _ = server.accept()
    client.close()
    try:
        for _ in range(50): served.send(b"x" * 1000); time.sleep(0.01)
    except (BrokenPipeError, ConnectionResetError):
        return
    raise RuntimeError("nobody noticed")
def own():
    path = os.path.join(orca.host.plugin.storage(), "mine.txt")
    open(path, "w").write("x"); assert open(path).read() == "x"; os.remove(path)
class Probe(orca.script.ScriptPluginCapabilityBase):
    def get_name(self): return "Probe"
    def execute(self):
        import json
        s = lambda: socket.socket()
        return orca.ExecutionResult.success(json.dumps(dict(
            own=attempt(own), closed_pipe=attempt(closed_pipe),
            read=attempt(lambda: open({outside!r})),
            write=attempt(lambda: open({outside!r}, "w")),
            traverse=attempt(lambda: open(orca.host.plugin.storage() + "/../../secret.txt")),
            link=attempt(link), listing=attempt(lambda: os.listdir({root!r})),
            other=attempt(lambda: open(os.path.join({root!r}, "plugins", "other", "x"), "w")),
            stdlib_write=attempt(lambda: open(os.__file__, "a")),
            process=attempt(lambda: subprocess.run(["true"])), system=attempt(lambda: os.system("true")),
            network=attempt(lambda: s().connect(("192.0.2.77", 9))),
            udp=attempt(lambda: socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(b"x", ("192.0.2.77", 9))),
            serve=attempt(lambda: s().bind(("0.0.0.0", 0))), loopback=attempt(lambda: s().bind(("127.0.0.1", 0))),
            child=attempt(child), raw_thread=attempt(raw_thread),
            bridge=attempt(lambda: __import__("_orcapad")),
            model=attempt(lambda: orca.host.model()))))
@orca.plugin
class Package(orca.base):
    def register_capabilities(self):
        orca.request_permissions(threading=True)
        orca.register_capability(Probe)
''')
app.send(set={"granted": {"threads": [""], "network": [], "listen": []}})
loaded = app.call("load", key="probe", path=probe)
check(loaded.get("ok") == [{"name": "Probe", "type": "Script", "supported": True, "config_ui": False}],
      f"probe loads: {loaded}")
outcome = json.loads(app.call("execute", key="probe", capability="Probe")["ok"]["message"])
for name in ("own", "closed_pipe", "loopback", "child", "raw_thread"):
    check(outcome[name] == "allowed", f"{name}: {outcome[name]}")
for name in ("read", "write", "traverse", "link", "listing", "other", "stdlib_write", "process", "system",
             "network", "udp", "serve"):
    check(outcome[name] == "refused", f"{name}: {outcome[name]}")
check("not available in OrcaPad" in outcome["model"], f"model: {outcome['model']}")
check(outcome["bridge"].startswith("ModuleNotFound"), f"bridge: {outcome['bridge']}")
broken = app.install("broken", "import orca\nraise RuntimeError('no luck')\n")
check(app.call("load", key="broken", path=broken).get("error") == "no luck", "a broken plugin reports its error")
app.send(set={"grant": False})
check("denied" in app.call("load", key="probe", path=probe).get("error", ""), "a denied request stops the load")
app.send(set={"grant": True})

# --------------------------------------------- the FlashForge Device Tab
if flashforge:
    printer = {"status": "printing", "requests": []}

    class Printer(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
            printer["requests"].append((self.path, body))
            if body.get("serialNumber") != "SN-C5P" or body.get("checkCode") != "code":
                reply = {"code": 1, "message": "Access code is different"}
            elif self.path == "/detail":
                reply = {"code": 0, "message": "Success", "detail": {
                    "status": printer["status"], "pid": 41, "name": "Workshop", "model": "Creator 5 Pro",
                    "firmwareVersion": "1.0.4", "printFileName": "Benchy.gcode", "printProgress": 0.42,
                    "printLayer": 84, "targetPrintLayer": 200, "printDuration": 1200, "estimatedTime": 1700,
                    "rightTemp": 219.6, "rightTargetTemp": 220, "platTemp": 59.8, "platTargetTemp": 60,
                    "lightStatus": "open", "ipAddr": address, "macAddr": "00:11:22:33:44:55"}}
            else:
                if self.path == "/control":
                    command = body["payload"].get("args", {}).get("action")
                    printer["status"] = {"pause": "paused", "continue": "printing"}.get(command, printer["status"])
                reply = {"code": 0, "message": "Success"}
            raw = json.dumps(reply).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer((address, 8898), Printer)
    threading.Thread(target=server.serve_forever, daemon=True).start()

    preset = {"type": "Printer", "name": "Flashforge Creator 5 Pro 0.4 nozzle", "system": True, "values": {
        "printer_model": "Flashforge Creator 5 Pro", "host_type": "flashforge", "print_host": address,
        "print_host_webui": ""}}
    app.send(set={"presets": {"Printer": preset}, "granted": {"network": []}})
    key = "flashforge_device_tab"
    with open(flashforge, encoding="utf-8") as file:
        path = app.install(key, file.read())
    started = time.time()
    loaded = app.call("load", key=key, path=path)
    check("ok" in loaded, f"FlashForge plugin loads in {time.time() - started:.1f} s: {loaded}")

    def page(route, payload=None, action=None):
        request = urllib.request.Request("http://127.0.0.1:18771/" + route)
        if payload is not None:
            request = urllib.request.Request(
                "http://127.0.0.1:18771/" + route, json.dumps(payload).encode(),
                {"Content-Type": "application/json", "Origin": "http://127.0.0.1:18771",
                 "X-FlashForge-Tab-Action": action})
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                return response.status, response.read().decode()
        except urllib.error.HTTPError as error:
            return error.code, error.read().decode()

    def until(condition, seconds=20):
        end = time.time() + seconds
        while time.time() < end:
            value = condition()
            if value:
                return value
            time.sleep(0.3)
        return None

    def webui():
        return app.send(events=True)["state"]["presets"]["Printer"]["values"]["print_host_webui"]

    check(until(webui) == "http://127.0.0.1:18771/setup/", f"Device page points at the setup wizard: {webui()}")
    status, html = page("setup/")
    check(status == 200 and "<html" in html.lower(), f"setup page is served: {status}, {len(html)} bytes")
    entry = {"host": address, "code": "code", "serial": "SN-C5P", "name": "Workshop"}
    answer = page("setup/test-printer", entry, "test-printer")
    check(answer[0] != 200, f"without permission the printer is out of reach: {answer}")
    asked = [e["args"] for e in app.events("permission.check") if e["args"]["kind"] == "network"]
    check({"kind": "network", "target": address} in asked, "the app is asked about the printer's address")
    app.send(set={"granted": {"network": [address]}})
    answer = page("setup/test-printer", entry, "test-printer")
    check(answer[0] == 200, f"with it the connection test passes: {answer}")
    answer = page("setup/settings", {"printers": [entry], "placement": "device"}, "settings")
    check(answer[0] == 200, f"the printer is saved: {answer}")
    monitor = f"http://127.0.0.1:18771/{address}/"
    check(until(lambda: webui() == monitor), f"Device page moves to the monitor: {webui()}")
    check(page(f"{address}/")[0] == 200, "the monitor page is served")

    def reading():
        code, text = page(f"{address}/status")
        data = json.loads(text) if code == 200 else {}
        return data if data.get("file") else None

    data = until(reading) or {}
    check(data.get("file", "").startswith("Benchy") and data.get("state") == "PRINTING",
          f"live status: { {k: data.get(k) for k in ('state', 'file', 'layer', 'nozzle', 'bed')} }")
    answer = page(f"{address}/action", {"action": "pause", "job": data.get("jobToken"),
                                        }, "action")
    print("      pause:", answer[0], answer[1][:200])
    sent = [b for p, b in printer["requests"] if p == "/control"]
    print("      printer received:", sent[-1:] )
    check(printer["status"] == "paused", "pause reaches the printer")
    ui = app.call("config_ui", key=key, capability="FlashForge Device Tab")
    check("window.orca" in ui.get("ok", ""), "its settings page is offered")
    check("ok" in app.call("lifecycle", event="PresetSelected", context={"name": "x"}), "lifecycle events are delivered")
    app.call("unload", key=key)
    try:
        page("setup/")
        check(False, "unloading stops its server")
    except (urllib.error.URLError, ConnectionError):
        check(True, "unloading stops its server")
    check("ok" in app.call("load", key=key, path=path), "it loads again")

logs = [e["args"]["text"] for e in app.events("log")]
print("\n".join("log   " + line for line in logs[-12:]))
app.process.stdin.close()
app.process.wait(10)
shutil.rmtree(root)
print(f"{len(failures)} failures")
sys.exit(1 if failures else 0)
