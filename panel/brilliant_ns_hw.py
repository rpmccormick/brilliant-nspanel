#!/usr/bin/python3.10
"""On-Panel Hardware Backlight, MIPI-DSI Unblank Guard, Non-Exclusive Input Wake & Stock-UI Rollback.

Runs on 127.0.0.1:8765 alongside `/usr/bin/qmlscene -platform eglfs` on Brilliant panels.
- Leaves `message_bus.service`, physical relays, BLE mesh, and `seat1` (`brilliant_captouch`)
  physical sliders 100% untouched.
- Intercepts stock `hardware.ini` MIPI-DSI blanking (`mipi_dsi_disable` in `/dev/kmsg`) and
  immediately writes `0` to `/sys/class/graphics/fb0/blank` so the RT050TC14I-F19 display &
  Goodix I2C touch controller (`/dev/input/event0`) stay responsive 24/7 while PWM
  `/sys/class/backlight/backlight_lcd/brightness` (`0..15`) handles dimming and night blackout.
- Reads actual sysfs brightness on every check so background `hardware.ini` writes to `0` are
  corrected immediately.
"""
from __future__ import annotations

import json
import os
import select
import struct
import subprocess
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BACKLIGHT_DIR = "/sys/class/backlight/backlight_lcd"
BRI_PATH = f"{BACKLIGHT_DIR}/brightness"
BL_POWER_PATH = f"{BACKLIGHT_DIR}/bl_power"
FB_BLANK_PATH = "/sys/class/graphics/fb0/blank"
FB_DEV = "/dev/fb0"
FB_PAN_PATH = "/sys/class/graphics/fb0/pan"
FB_STRIDE_PATH = "/sys/class/graphics/fb0/stride"

PANEL_ID = os.environ.get("NSPANEL_ID", "living").strip() or "living"
HUB_URL = os.environ.get("NSPANEL_HUB_URL", "http://192.168.1.50:8790").strip().rstrip("/")


def _unblank_fb0() -> None:
    try:
        if os.path.exists(FB_BLANK_PATH):
            with open(FB_BLANK_PATH, "w", encoding="utf-8") as fb:
                fb.write("0\n")
    except Exception:
        pass


def _read_sysfs_brightness() -> int:
    try:
        return int(open(BRI_PATH, "r", encoding="utf-8").read().strip())
    except Exception:
        return -1


class BacklightManager:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.active_brightness = max(1, min(15, int(os.environ.get("NSPANEL_ACTIVE_BRIGHTNESS", "14"))))
        self.idle_day_brightness = max(0, min(15, int(os.environ.get("NSPANEL_IDLE_DAY_BRIGHTNESS", "4"))))
        self.idle_night_brightness = max(0, min(15, int(os.environ.get("NSPANEL_IDLE_NIGHT_BRIGHTNESS", "0"))))
        self.hold_until = time.monotonic() + 65.0
        self.alert_until = 0.0
        self.forced_sleep = False
        self.current_written = -1
        _unblank_fb0()
        self.apply_now(force=True)

    def _is_night_quiet(self) -> bool:
        lt = time.localtime()
        mins = lt.tm_hour * 60 + lt.tm_min
        return mins >= (22 * 60 + 30) or mins < (7 * 60)

    def is_awake(self) -> bool:
        now = time.monotonic()
        return (not self.forced_sleep) and (now < self.hold_until or now < self.alert_until)

    def wake(self, level: int = 14, hold_s: float = 55.0, is_alert: bool = False) -> int:
        now = time.monotonic()
        with self._lock:
            self.forced_sleep = False
            self.hold_until = max(self.hold_until, now + max(5.0, hold_s))
            if is_alert:
                self.alert_until = max(self.alert_until, now + max(10.0, hold_s))
            if 5 <= level <= 15:
                self.active_brightness = level
        _unblank_fb0()
        return self.apply_now(force=True)

    def sleep_now(self) -> int:
        with self._lock:
            self.forced_sleep = True
            self.hold_until = 0.0
            self.alert_until = 0.0
        return self.apply_now(force=True)

    def set_active_level(self, level: int) -> int:
        lvl = max(1, min(15, int(level)))
        with self._lock:
            self.active_brightness = lvl
            self.forced_sleep = False
            self.hold_until = max(self.hold_until, time.monotonic() + 60.0)
        _unblank_fb0()
        return self.apply_now(force=True)

    def apply_now(self, force: bool = False) -> int:
        now = time.monotonic()
        with self._lock:
            if now < self.alert_until:
                target = 15
            elif self.forced_sleep:
                target = 0
            elif now < self.hold_until:
                target = self.active_brightness
            else:
                target = self.idle_night_brightness if self._is_night_quiet() else self.idle_day_brightness

            actual_hw = _read_sysfs_brightness()
            if force or target != self.current_written or (actual_hw >= 0 and actual_hw != target):
                try:
                    if os.path.exists(BL_POWER_PATH):
                        with open(BL_POWER_PATH, "w", encoding="utf-8") as pf:
                            pf.write("0\n")
                    with open(BRI_PATH, "w", encoding="utf-8") as bf:
                        bf.write(f"{target}\n")
                    self.current_written = target
                except Exception:
                    pass
            return self.current_written


BL = BacklightManager()


def _kmsg_unblank_watcher() -> None:
    """Intercept stock `hardware.ini` MIPI-DSI blanking (`mipi_dsi_disable`) via /dev/kmsg."""
    while True:
        fd = -1
        try:
            fd = os.open("/dev/kmsg", os.O_RDONLY | os.O_NONBLOCK)
            os.lseek(fd, 0, os.SEEK_END)
            while True:
                r, _, _ = select.select([fd], [], [], 5.0)
                if not r:
                    continue
                try:
                    msg = os.read(fd, 8192).decode("utf-8", errors="ignore")
                except OSError:
                    continue
                if "mipi_dsi_disable" in msg:
                    time.sleep(0.05)
                    _unblank_fb0()
                    BL.apply_now(force=True)
        except Exception:
            time.sleep(2.0)
        finally:
            if fd >= 0:
                try:
                    os.close(fd)
                except Exception:
                    pass


def _input_wake_watcher() -> None:
    """Non-exclusively watch LCD touch (/dev/input/event0) & capacitive sliders (/dev/input/event1)."""
    while True:
        fds = []
        for dev in ("/dev/input/event0", "/dev/input/event1"):
            try:
                if os.path.exists(dev):
                    fds.append(os.open(dev, os.O_RDONLY | os.O_NONBLOCK))
            except Exception:
                pass
        if not fds:
            time.sleep(5.0)
            continue
        try:
            last_wake = 0.0
            while True:
                r, _, _ = select.select(fds, [], [], 1.5)
                if r:
                    for fd in r:
                        try:
                            os.read(fd, 4096)
                        except OSError:
                            pass
                    now = time.monotonic()
                    if (now - last_wake) > 0.35:
                        BL.wake(level=BL.active_brightness, hold_s=55.0)
                        last_wake = now
                else:
                    BL.apply_now()
        except Exception:
            pass
        finally:
            for fd in fds:
                try:
                    os.close(fd)
                except Exception:
                    pass
            time.sleep(1.0)


def capture_fb0_png(width: int = 720, height: int = 1280) -> bytes:
    """Read active EglFS double/triple-buffered page from /dev/fb0 (32-bpp BGRA) as RGB PNG."""
    y_off = 0
    stride = width * 4
    try:
        if os.path.exists(FB_PAN_PATH):
            parts = open(FB_PAN_PATH, "r", encoding="utf-8").read().strip().split(",")
            if len(parts) >= 2:
                y_off = int(parts[1])
        if os.path.exists(FB_STRIDE_PATH):
            stride = int(open(FB_STRIDE_PATH, "r", encoding="utf-8").read().strip())
    except Exception:
        pass

    with open(FB_DEV, "rb") as fb:
        fb.seek(y_off * stride)
        raw = fb.read(height * stride)
    if len(raw) < height * stride:
        with open(FB_DEV, "rb") as fb:
            raw = fb.read(height * stride)

    rows = bytearray()
    row_bytes = width * 4
    for y in range(height):
        start = y * stride
        line_bgra = raw[start : start + row_bytes]
        if len(line_bgra) < row_bytes:
            line_bgra = line_bgra.ljust(row_bytes, b"\x00")
        rows.append(0)
        rgb = bytearray(width * 3)
        rgb[0::3] = line_bgra[2::4]
        rgb[1::3] = line_bgra[1::4]
        rgb[2::3] = line_bgra[0::4]
        rows.extend(rgb)

    def _chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", crc)

    ihdr = struct.pack("!IIBBBBB", width, height, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(rows), level=3)
    return b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", ihdr) + _chunk(b"IDAT", idat) + _chunk(b"IEND", b"")


def restore_stock_ui_async() -> None:
    def _worker() -> None:
        time.sleep(0.4)
        subprocess.call(["systemctl", "enable", "switch_ui_app.service"])
        subprocess.call(["systemctl", "disable", "brilliant-nspanel.service"])
        subprocess.Popen(["sh", "-c", "systemctl start switch_ui_app.service && systemctl stop brilliant-nspanel.service"])

    threading.Thread(target=_worker, daemon=True).start()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: object) -> None:
        return

    def _send_json(self, code: int, obj: dict) -> None:
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path.startswith("/health"):
            self._send_json(
                200,
                {
                    "ok": True,
                    "panel": PANEL_ID,
                    "hub_url": HUB_URL,
                    "awake": BL.is_awake(),
                    "brightness": _read_sysfs_brightness(),
                    "active_level": BL.active_brightness,
                },
            )
            return
        if self.path.startswith("/screenshot.png"):
            try:
                png = capture_fb0_png()
                self.send_response(200)
                self.send_header("Content-Type", "image/png")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(png)))
                self.end_headers()
                self.wfile.write(png)
            except Exception as exc:
                self._send_json(500, {"ok": False, "error": str(exc)})
            return
        self._send_json(404, {"ok": False})

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length) if length > 0 else b"{}"
        try:
            body = json.loads(raw.decode("utf-8", errors="replace")) if raw else {}
        except Exception:
            body = {}

        if self.path.startswith("/wake"):
            cur = BL.wake(
                level=int(body.get("level", BL.active_brightness)),
                hold_s=float(body.get("hold_s", 55.0)),
                is_alert=bool(body.get("alert", False)),
            )
            self._send_json(200, {"ok": True, "brightness": cur, "awake": BL.is_awake()})
            return
        if self.path.startswith("/brightness"):
            cur = BL.set_active_level(int(body.get("level", 14)))
            self._send_json(200, {"ok": True, "brightness": cur})
            return
        if self.path.startswith("/sleep"):
            cur = BL.sleep_now()
            self._send_json(200, {"ok": True, "brightness": cur})
            return
        if self.path.startswith("/stock_ui"):
            restore_stock_ui_async()
            self._send_json(200, {"ok": True, "restoring_stock_ui": True})
            return
        self._send_json(404, {"ok": False})


def main() -> None:
    threading.Thread(target=_kmsg_unblank_watcher, name="Kmsg-Unblank", daemon=True).start()
    threading.Thread(target=_input_wake_watcher, name="Input-Wake", daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", 8765), Handler).serve_forever()


if __name__ == "__main__":
    main()
