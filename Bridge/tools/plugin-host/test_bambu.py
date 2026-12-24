# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
"""bambu_lan.py against a simulated printer: implicit FTPS that insists on TLS
session reuse, and an MQTT broker that answers like a P1S.

    python3 test_bambu.py          the tests
    python3 test_bambu.py serve    only the printer, on its real ports, for
                                   the UI test on a simulator
"""
import json
import os
import pathlib
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[2] / "Sources/OrcaPad/Resources/Plugins"))
import bambu_lan  # noqa: E402

SERIAL, CODE = "01P00A000000001", "12345678"
failures = 0


def check(condition, what):
    global failures
    if not condition:
        failures += 1
        print("FAIL", what)


class Printer:
    def __init__(self, folder, ports=(0, 0), strict=True):
        self.strict = strict
        certificate, key = folder / "cert.pem", folder / "key.pem"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", certificate,
             "-days", "30", "-subj", f"/C=CN/O=Simulated/CN={SERIAL}"], check=True, capture_output=True)
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(certificate, key)
        self.files, self.commands = {}, []
        self.state, self.signed_only, self.reused = "IDLE", False, []
        self.ftp = self.listen(self.serve_ftp, ports[0])
        self.mqtt = self.listen(self.serve_mqtt, ports[1])

    def listen(self, serve, port):
        # A port below 1024 needs no rights on macOS when it is on every
        # address.
        listener = socket.create_server(("" if port else "127.0.0.1", port))

        def loop():
            while True:
                client, _ = listener.accept()
                threading.Thread(target=self.guarded, args=(serve, client), daemon=True).start()
        threading.Thread(target=loop, daemon=True).start()
        return listener.getsockname()[1]

    def guarded(self, serve, client):
        try:
            with self.context.wrap_socket(client, server_side=True) as secured:
                serve(secured)
        except OSError:
            pass

    def serve_ftp(self, control):
        reader = control.makefile("r")

        def say(text):
            control.sendall(text.encode() + b"\r\n")
        say("220 ready")
        data, user = None, False
        for line in reader:
            verb, _, rest = line.strip().partition(" ")
            if verb == "USER":
                say("331 password")
            elif verb == "PASS":
                user = rest == CODE
                say("230 in" if user else "530 no")
            elif verb in ("PBSZ", "PROT", "TYPE") and user:
                say("200 ok")
            elif verb == "PASV" and user:
                data = socket.create_server(("127.0.0.1", 0))
                port = data.getsockname()[1]
                # A wrong address on purpose: clients must use the known one.
                say(f"227 Entering ({'10,255,255,1'},{port >> 8},{port & 255})")
            elif verb == "STOR" and user:
                say("150 go")
                raw, _ = data.accept()
                with self.context.wrap_socket(raw, server_side=True) as secured:
                    self.reused.append(secured.session_reused)
                    if self.strict and not secured.session_reused:
                        say("522 SSL connection failed: session reuse required")
                        continue
                    content = b""
                    try:
                        while block := secured.recv(65536):
                            content += block
                    except ssl.SSLEOFError:
                        pass
                self.files[rest] = content
                say("226 done")
            else:
                say("500 what")

    def serve_mqtt(self, client):
        buffer = b""

        def packet():
            nonlocal buffer
            while True:
                for at in range(2, 6):
                    if len(buffer) >= at and not buffer[at - 1] & 0x80:
                        size = sum((buffer[1 + i] & 0x7F) << (7 * i) for i in range(at - 1))
                        if len(buffer) >= at + size:
                            result = buffer[0], buffer[at:at + size]
                            buffer = buffer[at + size:]
                            return result
                        break
                more = client.recv(65536)
                if not more:
                    raise OSError("gone")
                buffer += more

        def publish(message):
            topic = f"device/{SERIAL}/report".encode()
            body = struct.pack(">H", len(topic)) + topic + json.dumps(message).encode()
            size, length = b"", len(body)
            while True:
                size += bytes([length % 128 | (0x80 if length >= 128 else 0)])
                length //= 128
                if not length:
                    break
            client.sendall(b"\x30" + size + body)

        _, hello = packet()
        fields, at = [], 10
        while at < len(hello):
            length = struct.unpack(">H", hello[at:at + 2])[0]
            fields.append(hello[at + 2:at + 2 + length].decode())
            at += 2 + length
        good = fields[1:] == ["bblp", CODE]
        client.sendall(bytes([0x20, 2, 0, 0 if good else 5]))
        if not good:
            return
        while True:
            header, body = packet()
            if header & 0xF0 == 0x80:
                client.sendall(b"\x90\x03" + body[:2] + b"\0")
                publish({"print": {"command": "push_status", "wifi_signal": "-40dBm"}})
            elif header & 0xF0 == 0x30:
                length = struct.unpack(">H", body[:2])[0]
                assert body[2:2 + length].decode() == f"device/{SERIAL}/request"
                message = json.loads(body[2 + length:])
                self.commands.append(message)
                if "pushing" in message:
                    publish({"print": {
                        "command": "push_status", "gcode_state": self.state, "nozzle_temper": 219.9,
                        "nozzle_target_temper": 220, "bed_temper": 60.1, "bed_target_temper": 60,
                        "mc_percent": 42, "mc_remaining_time": 28, "layer_num": 84, "total_layer_num": 200,
                        "subtask_name": "Benchy", "ams": {"ams": [{"id": "0", "tray": [
                            {"id": "0", "tray_type": "PLA", "tray_color": "FF0000FF", "tray_sub_brands": "PLA Basic"},
                            {"id": "1"},
                            {"id": "2", "tray_type": "PETG", "tray_color": "00AE42FF"}]}]},
                        "vt_tray": {"id": "254", "tray_type": "TPU", "tray_color": "000000FF"},
                        "padding": "x" * 20000}})
                else:
                    asked = message["print"]
                    answer = {"command": asked["command"], "sequence_id": asked["sequence_id"], "result": "success"}
                    if self.signed_only:
                        answer |= {"result": "failed", "reason": "mqtt message verify failed"}
                    elif asked["command"] == "project_file":
                        self.state = "PREPARE"
                    publish({"print": answer})
            elif header & 0xF0 == 0xE0:
                return


def problem(call, *values, **named):
    try:
        call(*values, **named)
    except bambu_lan.PrinterError as error:
        return str(error)
    return ""


if sys.argv[1:] == ["serve"]:
    with tempfile.TemporaryDirectory() as folder:
        Printer(pathlib.Path(folder), (990, 8883), strict=False)
        print("simulated printer, access code", CODE, flush=True)
        threading.Event().wait()

with tempfile.TemporaryDirectory() as folder:
    folder = pathlib.Path(folder)
    printer = Printer(folder)
    bambu_lan.FTPS_PORT, bambu_lan.MQTT_PORT = printer.ftp, printer.mqtt
    bambu_lan.TIMEOUT = 4
    where = dict(host="127.0.0.1", code=CODE)

    now = bambu_lan.status(**where)
    check(now["serial"] == SERIAL and now["model"] == "P1S", f"serial from the certificate: {now['serial']}")
    check((now["percent"], now["layer"], now["layers"], now["minutes_left"]) == (42, 84, 200, 28), "progress")
    check([tray["slot"] for tray in now["trays"]] == [0, 2], "slots with filament")
    check(now["trays"][0] == {"slot": 0, "label": "A1", "type": "PLA", "colour": "#FF0000",
                              "name": "PLA Basic"}, "tray")
    check(now["external"]["type"] == "TPU" and now["has_ams"], "external spool")

    check("access code" in problem(bambu_lan.status, "127.0.0.1", "wrong"), "wrong code")
    check("not 01P0" in problem(bambu_lan.status, "127.0.0.1", CODE, "01P0OTHER"), "another printer")
    check("does not answer" in problem(bambu_lan.status, "127.0.0.1:1", CODE)
          or "not an address" in problem(bambu_lan.status, "127.0.0.1:1", CODE), "bad address")

    model = folder / "model.gcode.3mf"
    model.write_bytes(os.urandom(3_000_000))
    sent = bambu_lan.send("job1", path=str(model), name="Größe (final)/x.gcode.3mf", start=True, plate=2,
                          trays=[2, -1], use_ams=True, **where)
    check(sent == {"file": "Gr_e _final_x.gcode.3mf", "started": True}, f"sent {sent}")
    check(printer.files.get(sent["file"]) == model.read_bytes(), "the file arrived whole")
    check(printer.reused == [True], "the data connection resumed the TLS session")
    order = [m["print"] for m in printer.commands if "print" in m][-1]
    check(order["param"] == "Metadata/plate_2.gcode" and order["url"] == f"ftp:///{sent['file']}", "print order")
    check(order["ams_mapping"] == [2, -1] and order["use_ams"] is True, "filament mapping")
    check(bambu_lan.progress("job1")["step"] == "waiting", "the finished job is forgotten")

    printer.state = "RUNNING"
    before = len(printer.files)
    check("busy" in problem(bambu_lan.send, "job2", path=str(model), name="b", start=True, **where), "busy")
    check(len(printer.files) == before, "nothing uploaded to a busy printer")
    printer.state = "IDLE"
    only = bambu_lan.send("job3", path=str(model), name="only", start=False, **where)
    check(only == {"file": "only.gcode.3mf", "started": False}, "upload only")
    check(bambu_lan.command(name="pause", **where) is True, "pause")
    check([m for m in printer.commands if "print" in m][-1]["print"]["command"] == "pause", "pause arrived")
    printer.signed_only = True
    check("Developer Mode" in problem(bambu_lan.command, name="stop", **where), "signed commands only")
    bambu_lan.cancel("job4")
    check(problem(bambu_lan.send, "job4", path=str(model), name="c", start=False, **where) == "Cancelled.",
          "cancel")
    check("access code" in problem(bambu_lan.send, "job5", "127.0.0.1", "wrong", str(model), "d", False),
          "upload with a wrong code")

print(f"bambu_lan: {failures} failures")
sys.exit(1 if failures else 0)
