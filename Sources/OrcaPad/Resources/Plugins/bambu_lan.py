# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 OrcaPad contributors
"""Bambu Lab printers on the local network, for the app's Device page.

Speaks to the printer itself with the access code its screen shows: MQTT over
TLS on port 8883 for status and commands, FTP over TLS on port 990 for files.
Nothing goes through Bambu's cloud and nothing pretends to be Bambu's
software; printers that only take signed commands need their own "Developer
Mode" switched on. Part of OrcaPad (it borrows the plugin host's Python for
its TLS session reuse, which the printers insist on), not a plugin.
"""

import ftplib
import json
import os
import re
import socket
import ssl
import struct
import threading
import time

FTPS_PORT = 990
MQTT_PORT = 8883
USER = "bblp"
TIMEOUT = 12


class PrinterError(Exception):
    """A message for the user."""


# ------------------------------------------------------------------- TLS

def _context():
    # The certificate is signed by Bambu's own authority; what identifies the
    # printer is the serial number in it, see _serial_of().
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    return context


def _der(data, at):
    """Tag, content start and end of the DER value at `at`."""
    tag, length, at = data[at], data[at + 1], at + 2
    if length & 0x80:
        size = length & 0x7F
        length = int.from_bytes(data[at:at + size], "big")
        at += size
    return tag, at, at + length


def _serial_of(certificate):
    """The subject's common name in a DER certificate: the serial number."""
    try:
        _, at, _ = _der(certificate, 0)            # Certificate
        _, at, _ = _der(certificate, at)           # TBSCertificate
        tag, _, end = _der(certificate, at)
        if tag == 0xA0:                            # version
            at = end
        for _ in range(4):                         # serial, algorithm, issuer, validity
            _, _, at = _der(certificate, at)
        _, start, end = _der(certificate, at)      # subject
        subject = certificate[start:end]
        found = subject.rfind(b"\x06\x03\x55\x04\x03")
        if found < 0:
            return ""
        _, start, end = _der(subject, found + 5)
        return subject[start:end].decode("utf-8", "replace")
    except IndexError:
        return ""


def _connect(host, port, context, session=None):
    try:
        plain = socket.create_connection((host, port), timeout=TIMEOUT)
    except socket.gaierror:
        raise PrinterError(f"{host} is not an address on this network.") from None
    except (TimeoutError, OSError) as error:
        raise PrinterError(
            f"The printer does not answer at {host} (port {port}): {error.strerror or 'no answer'}. "
            "Check the address, and that this device is on the same network.") from None
    try:
        return context.wrap_socket(plain, server_hostname=host, session=session)
    except (ssl.SSLError, OSError) as error:
        plain.close()
        raise PrinterError(f"No secure connection to {host}: {error}") from None


def _check_serial(secured, expected):
    serial = _serial_of(secured.getpeercert(binary_form=True) or b"")
    if expected and serial and serial != expected:
        secured.close()
        raise PrinterError(
            f"The printer at this address has serial number {serial}, not {expected}. "
            "Its address has probably changed.")
    return serial or expected


# ------------------------------------------------------------------ MQTT

class _Mqtt:
    """As much of MQTT 3.1.1 as a printer needs."""

    def __init__(self, host, code, serial):
        self.socket = _connect(host, MQTT_PORT, _context())
        try:
            self.serial = _check_serial(self.socket, serial)
            if not self.serial:
                raise PrinterError("The printer did not say its serial number. Please enter it.")
            self._buffer = b""
            self._sequence = int(time.time()) % 100000
            name = f"orcapad-{os.urandom(4).hex()}"
            self._send(0x10, self._text("MQTT") + bytes([4, 0xC2]) + struct.pack(">H", 30)
                       + self._text(name) + self._text(USER) + self._text(code))
            kind, body = self._packet(time.monotonic() + TIMEOUT)
            if kind != 0x20 or len(body) < 2:
                raise PrinterError("The printer gave an unexpected answer.")
            if body[1] in (4, 5):
                raise PrinterError("The printer refused the access code.")
            if body[1]:
                raise PrinterError(f"The printer refused the connection (code {body[1]}).")
            self._send(0x82, struct.pack(">H", 1) + self._text(f"device/{self.serial}/report") + b"\0")
        except BaseException:
            self.socket.close()
            raise

    @staticmethod
    def _text(value):
        raw = value.encode()
        return struct.pack(">H", len(raw)) + raw

    def _send(self, header, body):
        length, size = len(body), b""
        while True:
            size += bytes([length % 128 | (0x80 if length >= 128 else 0)])
            length //= 128
            if not length:
                break
        try:
            self.socket.sendall(bytes([header]) + size + body)
        except OSError as error:
            raise PrinterError(f"The connection to the printer broke: {error}") from None

    def _packet(self, deadline):
        """The next packet, or (0, b"") when `deadline` passes first."""
        while True:
            size, shift, at = 0, 0, 1
            while at < len(self._buffer):
                byte = self._buffer[at]
                size |= (byte & 0x7F) << shift
                shift += 7
                at += 1
                if not byte & 0x80:
                    if len(self._buffer) < at + size:
                        break
                    packet = self._buffer[0] & 0xF0, self._buffer[at:at + size]
                    header = self._buffer[0]
                    self._buffer = self._buffer[at + size:]
                    if packet[0] == 0x30 and header & 0x06:       # QoS 1 and 2 carry an id
                        topic = struct.unpack(">H", packet[1][:2])[0]
                        packet = packet[0], packet[1][:2 + topic] + packet[1][4 + topic:]
                    return packet
            left = deadline - time.monotonic()
            if left <= 0:
                return 0, b""
            self.socket.settimeout(left)
            try:
                more = self.socket.recv(65536)
            except (TimeoutError, ssl.SSLWantReadError):
                return 0, b""
            except OSError as error:
                raise PrinterError(f"The connection to the printer broke: {error}") from None
            if not more:
                raise PrinterError("The printer closed the connection. Is the access code right?")
            self._buffer += more

    def reports(self, seconds):
        """The printer's messages, for at most `seconds`."""
        deadline = time.monotonic() + seconds
        while True:
            kind, body = self._packet(deadline)
            if not kind:
                return
            if kind != 0x30:
                continue
            topic = struct.unpack(">H", body[:2])[0]
            try:
                message = json.loads(body[2 + topic:])
            except ValueError:
                continue
            if isinstance(message, dict):
                yield message

    def request(self, section, command, **fields):
        self._sequence += 1
        sequence = str(self._sequence)
        body = json.dumps({section: {"sequence_id": sequence, "command": command, **fields}})
        self._send(0x30, self._text(f"device/{self.serial}/request") + body.encode())
        return sequence

    def close(self):
        try:
            self._send(0xE0, b"")
        except PrinterError:
            pass
        self.socket.close()


def _refusal(answer):
    reason = str(answer.get("reason") or answer.get("err_code") or "no reason given")
    if "verif" in reason.lower():
        return PrinterError(
            "The printer only takes commands signed by Bambu's software. Switch on “LAN Only Mode” "
            "and then “Developer Mode” in its network settings.")
    return PrinterError(f"The printer refused: {reason}")


def _command(mqtt, command, seconds=10, **fields):
    """Sends a print command and waits for its answer."""
    sequence = mqtt.request("print", command, **fields)
    for message in mqtt.reports(seconds):
        answer = message.get("print") or {}
        if answer.get("command") != command or str(answer.get("sequence_id", sequence)) != sequence:
            continue
        if str(answer.get("result", "success")).lower() not in ("success", ""):
            raise _refusal(answer)
        return True
    return False                       # some firmware answers by just doing it


# ---------------------------------------------------------------- status

_MODELS = {"01S": "P1P", "01P": "P1S", "00M": "X1 Carbon", "00W": "X1", "03W": "X1E",
           "030": "A1 mini", "039": "A1", "094": "H2D", "093": "H2S", "22E": "P2S"}


def _merge(state, change):
    for key, value in change.items():
        if isinstance(value, dict) and isinstance(state.get(key), dict):
            _merge(state[key], value)
        else:
            state[key] = value


def _number(value, default=0.0):
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def _tray(tray, slot, label):
    colour = str(tray.get("tray_color") or "")
    return {"slot": slot, "label": label, "type": str(tray.get("tray_type") or ""),
            "colour": "#" + colour[:6] if len(colour) >= 6 else "",
            "name": str(tray.get("tray_sub_brands") or "")}


def _describe(state, serial):
    trays = []
    units = (state.get("ams") or {}).get("ams") or []
    for unit in units:
        number = int(_number(unit.get("id")))
        for tray in unit.get("tray") or []:
            index = int(_number(tray.get("id")))
            # The four-slot units count on; single-slot ones start at 128.
            slot = number if number >= 128 else number * 4 + index
            name = f"{chr(65 + number)}{index + 1}" if number < 26 else f"HT {number - 127}"
            if tray.get("tray_type"):
                trays.append(_tray(tray, slot, name))
    external = state.get("vt_tray")
    return {
        "serial": serial,
        "model": _MODELS.get(serial[:3], "Bambu Lab printer"),
        "state": str(state.get("gcode_state") or "UNKNOWN"),
        "job": str(state.get("subtask_name") or ""),
        "percent": int(_number(state.get("mc_percent"))),
        "minutes_left": int(_number(state.get("mc_remaining_time"))),
        "layer": int(_number(state.get("layer_num"))),
        "layers": int(_number(state.get("total_layer_num"))),
        "nozzle": _number(state.get("nozzle_temper")),
        "nozzle_target": _number(state.get("nozzle_target_temper")),
        "bed": _number(state.get("bed_temper")),
        "bed_target": _number(state.get("bed_target_temper")),
        "chamber": _number(state.get("chamber_temper")),
        "error": int(_number(state.get("print_error"))),
        "has_ams": bool(units),
        "trays": trays,
        "external": _tray(external, 254, "External spool") if isinstance(external, dict) else None,
    }


def status(host, code, serial=""):
    mqtt = _Mqtt(host, code, serial)
    try:
        mqtt.request("pushing", "pushall", version=1, push_target=1)
        state = {}
        for message in mqtt.reports(TIMEOUT):
            _merge(state, message.get("print") or {})
            # Small changes arrive too; the full report has the temperatures
            # and the job state together.
            if "gcode_state" in state and "nozzle_temper" in state and "bed_temper" in state:
                return _describe(state, mqtt.serial)
        raise PrinterError("The printer is connected but does not report its state.")
    finally:
        mqtt.close()


def command(host, code, name, serial=""):
    if name not in ("pause", "resume", "stop"):
        raise ValueError(name)
    mqtt = _Mqtt(host, code, serial)
    try:
        return _command(mqtt, name, param="")
    finally:
        mqtt.close()


# ------------------------------------------------------------------ files

class _Ftps(ftplib.FTP_TLS):
    """Implicit FTPS whose data connections resume the control session."""

    def open(self, host, code, serial):
        self.host = host
        self.timeout = TIMEOUT
        self.sock = _connect(host, FTPS_PORT, self.context)
        self.af = self.sock.family
        self.serial = _check_serial(self.sock, serial)
        self.sock.settimeout(TIMEOUT)
        self.file = self.sock.makefile("r", encoding=self.encoding)
        self.welcome = self.getresp()
        try:
            ftplib.FTP.login(self, USER, code)
        except ftplib.error_perm:
            raise PrinterError("The printer refused the access code.") from None
        self.prot_p()

    def ntransfercmd(self, command, rest=None):
        connection, size = ftplib.FTP.ntransfercmd(self, command, rest)
        if self._prot_p:
            connection = self.context.wrap_socket(
                connection, server_hostname=self.host, session=self.sock.session)
        return connection, size


_jobs = {}
_jobs_lock = threading.Lock()


def progress(job):
    with _jobs_lock:
        return dict(_jobs.get(job) or {"sent": 0, "size": 0, "step": "waiting"})


def cancel(job):
    with _jobs_lock:
        _jobs.setdefault(job, {"sent": 0, "size": 0, "step": "waiting"})["cancelled"] = True
    return True


def _update(job, **values):
    with _jobs_lock:
        entry = _jobs.setdefault(job, {"sent": 0, "size": 0, "step": "waiting"})
        entry.update(values)
        if entry.get("cancelled"):
            raise PrinterError("Cancelled.")


def remote_name(name):
    """What the printer's file system and its URL parser both take."""
    stem = re.sub(r"\.(gcode\.3mf|3mf|gcode)$", "", name, flags=re.IGNORECASE)
    stem = re.sub(r"[^A-Za-z0-9._ -]+", "_", stem).strip(" ._") or "OrcaPad"
    return stem[:80] + ".gcode.3mf"


def _upload(job, host, code, serial, path, name):
    size = os.path.getsize(path)
    _update(job, size=size, step="uploading")
    ftps = _Ftps(context=_context())
    try:
        ftps.open(host, code, serial)
        ftps.voidcmd("TYPE I")
        with open(path, "rb") as source:
            data = ftps.transfercmd(f"STOR {name}")
            try:
                data.settimeout(60)
                sent = 0
                while block := source.read(65536):
                    data.sendall(block)
                    sent += len(block)
                    _update(job, sent=sent)
                # No TLS goodbye: the printers never answer it. Ending only our
                # half and waiting for theirs loses nothing on the way.
                data.shutdown(socket.SHUT_WR)
                try:
                    while data.recv(4096):
                        pass
                except OSError:
                    pass
            finally:
                data.close()
        ftps.sock.settimeout(60)
        ftps.voidresp()
        return ftps.serial
    except (ftplib.Error, EOFError, OSError) as error:
        raise PrinterError(f"The upload failed: {error}") from None
    finally:
        ftps.close()


def send(job, host, code, path, name, start, serial="", plate=1, trays=None, use_ams=False,
         bed_levelling=True, flow_calibration=False, vibration_calibration=False, timelapse=False):
    """Uploads a sliced .gcode.3mf and, when asked, prints its plate."""
    try:
        name = remote_name(name)
        mqtt = None
        if start:
            # Before a long upload: can it print now, and may we tell it to?
            now = status(host, code, serial)
            if now["state"] in ("RUNNING", "PAUSE", "PREPARE", "SLICING"):
                raise PrinterError("The printer is busy with another print.")
            serial = now["serial"]
        serial = _upload(job, host, code, serial, path, name)
        if not start:
            return {"file": name, "started": False}
        _update(job, step="starting")
        mqtt = _Mqtt(host, code, serial)
        try:
            _command(
                mqtt, "project_file", param=f"Metadata/plate_{int(plate)}.gcode",
                url=f"ftp:///{name}", file=name, md5="",
                subtask_name=name[:-len(".gcode.3mf")],
                project_id="0", profile_id="0", task_id="0", subtask_id="0",
                bed_type="auto", timelapse=timelapse, bed_leveling=bed_levelling,
                bed_levelling=bed_levelling, flow_cali=flow_calibration,
                vibration_cali=vibration_calibration, layer_inspect=False,
                use_ams=use_ams, ams_mapping=list(trays or []))
        finally:
            mqtt.close()
        return {"file": name, "started": True}
    finally:
        with _jobs_lock:
            _jobs.pop(job, None)


def run(action, **values):
    return {"status": status, "command": command, "send": send,
            "progress": progress, "cancel": cancel}[action](**values)
