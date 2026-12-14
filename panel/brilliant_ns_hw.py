#!/usr/bin/python3.10
"""On-Panel Hardware Backlight, Zero-Blink VFS MIPI-DSI Guard, 5-Pair CapTouch Slider Driver & Rollback Daemon.

Runs on 127.0.0.1:8765 alongside `/usr/bin/qmlscene -platform eglfs` on rooted Brilliant panels (1G–4G).
Key hardware features:
1. Zero-Blink VFS MIPI-DSI Guard:
   Stock `hardware.ini` writes `1` to `/sys/class/graphics/fb0/blank` and `0` to
   `/sys/class/backlight/backlight_lcd/brightness` every ~10.5s when `switch_ui_app` is stopped.
   Opening persistent `O_RDWR` kernel FDs before bind-mounting `/tmp/nspanel_*_guard` sink files
   retains instant hardware PWM control (`0..15`) with zero `mipi_dsi_disable` blinks while keeping
   `/data/switch-ui` completely untouched.
2. Direct Zero-Lag `/dev/input/event1` (`brilliant_captouch`) 5-Pair Physical Slider Remapper:
   Stock `/etc/udev/rules.d/99-captouch-seat.rules` isolates physical capacitive troughs onto `seat1`,
   leaving `seat0` (`libinput` LCD touchscreen) crosstalk-free. `CapTouchSliderDriver` reads `event1`
   non-exclusively (`O_RDONLY | O_NONBLOCK`, seeded via `EVIOCGABS`), exposes 24 Hz state on
   `GET http://127.0.0.1:8765/sliders`, dynamically remaps across 5 configured pairs (room lights,
   motorized shades, and local hardware PWM brightness + ALSA `Speaker-Gain` volume), and resets to
   Pair 0 automatically when returning to ambient/idle mode.
"""
from __future__ import annotations

import fcntl
import json
import math
import os
import re
import select
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.request
import wave
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, Optional

BACKLIGHT_DIR = "/sys/class/backlight/backlight_lcd"
BRI_PATH = f"{BACKLIGHT_DIR}/brightness"
BL_POWER_PATH = f"{BACKLIGHT_DIR}/bl_power"
FB_BLANK_PATH = "/sys/class/graphics/fb0/blank"
FB_DEV = "/dev/fb0"
FB_PAN_PATH = "/sys/class/graphics/fb0/pan"
FB_STRIDE_PATH = "/sys/class/graphics/fb0/stride"

GUARD_BLANK = "/tmp/nspanel_fb0_blank_guard"
GUARD_BRI = "/tmp/nspanel_bri_guard"

# Linux input_event on 32-bit ARMv7 = 16 bytes (tv_sec, tv_usec, type, code, value)
EV_SYN = 0x00
EV_KEY = 0x01
EV_ABS = 0x03
SYN_REPORT = 0x00
BTN_TOUCH = 0x14A  # 330
ABS_X = 0x00
ABS_Y = 0x01
ABS_MT_SLOT = 0x2F  # 47
ABS_MT_POSITION_X = 0x35  # 53
ABS_MT_POSITION_Y = 0x36  # 54
ABS_MT_TRACKING_ID = 0x39  # 57
INPUT_EVENT_STRUCT = struct.Struct("<IIHHi")


def detect_panel_id() -> str:
    env_id = os.environ.get("NSPANEL_ID", "").strip()
    if env_id:
        return env_id
    host = socket.gethostname().lower()
    if "3gang" in host or "3-gang" in host or "entry" in host:
        return "entry"
    return "living"


def is_two_gang_panel() -> bool:
    host = socket.gethostname().lower()
    if "2gang" in host or "2-gang" in host:
        return True
    try:
        if os.path.exists("/etc/brilliant-mqtt.env"):
            txt = open("/etc/brilliant-mqtt.env", "r", encoding="utf-8").read().lower()
            if "2gang" in txt or "2-gang" in txt:
                return True
    except Exception:
        pass
    return PANEL_ID in ("living", "2g")


PANEL_ID = detect_panel_id()
HUB_URL = os.environ.get("NSPANEL_HUB_URL", "http://192.168.1.50:8790").strip().rstrip("/")
SYSTEM_PAIR_IDX = int(os.environ.get("NSPANEL_SYSTEM_PAIR_INDEX", "4"))
MAX_PAIR_IDX = max(0, SYSTEM_PAIR_IDX)
SLIDER_DISPATCH_ENABLED = os.environ.get("NSPANEL_SLIDER_DISPATCH", "1").strip() not in ("0", "false", "False")


def release_sysfs_guards() -> None:
    for target in (FB_BLANK_PATH, BRI_PATH):
        try:
            subprocess.call(["umount", "-l", target], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except Exception:
            pass


# Stock Brilliant firmware often leaves /etc/localtime at UTC; honor NSPANEL_TZ when configured.
if os.environ.get("NSPANEL_TZ"):
    os.environ["TZ"] = os.environ["NSPANEL_TZ"]
    try:
        time.tzset()
    except Exception:
        pass

STATE_DIR = os.environ.get("NSPANEL_STATE_DIR", "/opt/brilliant-nspanel/state")
BACKLIGHT_CFG_PATH = f"{STATE_DIR}/backlight.json"
VOLUME_CFG_PATH = f"{STATE_DIR}/volume.json"
CHIME_WAV_PATH = "/tmp/nspanel_vol_chime.wav"
DEFAULT_DAY_LEVEL = max(2, min(15, int(os.environ.get("NSPANEL_DAY_BRIGHTNESS", os.environ.get("NSPANEL_ACTIVE_BRIGHTNESS", "8")))))


def _ensure_state_dir() -> None:
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
    except Exception:
        pass


def ensure_soft_chime_wav(path: str = CHIME_WAV_PATH) -> str:
    """Synthesize a soft 659.25/880 Hz Hanning-windowed stereo 16 kHz confirmation chime WAV."""
    if os.path.exists(path) and os.path.getsize(path) > 1000:
        return path
    sr = 16000
    amp = 2450.0
    samples: list[int] = [0] * int(sr * 0.045)
    gap = [0] * int(sr * 0.025)
    for f_hz in (659.25, 880.0):
        n = int(sr * 0.075)
        for i in range(n):
            env_w = 0.5 * (1.0 - math.cos(2.0 * math.pi * i / max(1, n - 1)))
            val = int(round(math.sin(2.0 * math.pi * f_hz * (i / float(sr))) * env_w * amp))
            samples.append(max(-32767, min(32767, val)))
        samples.extend(gap)
    samples.extend([0] * int(sr * 0.360))
    raw = bytearray(len(samples) * 4)
    off = 0
    for s in samples:
        struct.pack_into("<hh", raw, off, s, s)
        off += 4
    try:
        with wave.open(path, "wb") as wf:
            wf.setnchannels(2)
            wf.setsampwidth(2)
            wf.setframerate(sr)
            wf.writeframes(bytes(raw))
    except Exception:
        pass
    return path


class BacklightManager:
    """Time-of-day aware PWM backlight (`0..15`) with VFS kernel-FD blanking guard & 3-tier display mode.

    Tiers:
      - `interactive`: touch or physical slider active (day 8/15, evening 6/15, night 5/15, or user-set)
      - `ambient`:     room-wash motion holds ~20% dimmed screensaver (3/15 day, 2/15 night) for 30 min
      - `off`:         0/15 true backlight sleep while Goodix I2C touch stays live for instant single-tap wake
      - `alert`:       15/15 max brightness for fullscreen doorbell/camera motion takeover
    """

    TOUCH_HOLD_S = 42.0
    AMBIENT_WASH_HOLD_S = 1800.0

    def __init__(self) -> None:
        _ensure_state_dir()
        self._lock = threading.Lock()
        self.day_level = DEFAULT_DAY_LEVEL
        self.manual_level: Optional[int] = None
        try:
            cfg = json.load(open(BACKLIGHT_CFG_PATH, "r", encoding="utf-8"))
            self.day_level = max(2, min(15, int(cfg.get("day_level", DEFAULT_DAY_LEVEL))))
        except Exception:
            pass

        now = time.monotonic()
        self.touch_until = now + 35.0
        self.ambient_until = now + self.AMBIENT_WASH_HOLD_S
        self.alert_until = 0.0
        self.forced_sleep = False
        self.current_written = -1
        self._was_interactive = True
        self._fd_blank = -1
        self._fd_bri = -1

        self._setup_exclusive_sysfs_handles()
        self.apply_now(force=True)

    @property
    def active_brightness(self) -> int:
        return self.day_level

    def _setup_exclusive_sysfs_handles(self) -> None:
        release_sysfs_guards()
        try:
            if os.path.exists(BL_POWER_PATH):
                with open(BL_POWER_PATH, "w", encoding="utf-8") as pf:
                    pf.write("0\n")
            if os.path.exists(FB_BLANK_PATH):
                with open(FB_BLANK_PATH, "w", encoding="utf-8") as fb:
                    fb.write("0\n")
                self._fd_blank = os.open(FB_BLANK_PATH, os.O_RDWR)
            if os.path.exists(BRI_PATH):
                self._fd_bri = os.open(BRI_PATH, os.O_RDWR)
        except Exception:
            pass

        # Bind-mount sink files so stock hardware.ini's 10.5s blanking loop never touches real MIPI-DSI / PWM
        try:
            with open(GUARD_BLANK, "w", encoding="utf-8") as gf:
                gf.write("0\n")
            with open(GUARD_BRI, "w", encoding="utf-8") as gf:
                gf.write(f"{self.day_level}\n")
            if self._fd_blank >= 0:
                subprocess.call(["mount", "--bind", GUARD_BLANK, FB_BLANK_PATH], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if self._fd_bri >= 0:
                subprocess.call(["mount", "--bind", GUARD_BRI, BRI_PATH], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except Exception:
            pass

    def unblank_hw(self) -> None:
        try:
            if self._fd_blank >= 0:
                os.pwrite(self._fd_blank, b"0\n", 0)
            elif os.path.exists(FB_BLANK_PATH):
                with open(FB_BLANK_PATH, "w", encoding="utf-8") as fb:
                    fb.write("0\n")
        except Exception:
            pass

    def read_hw_brightness(self) -> int:
        try:
            if self._fd_bri >= 0:
                raw = os.pread(self._fd_bri, 16, 0).decode("utf-8", errors="ignore").strip()
                return int(raw)
            return int(open(BRI_PATH, "r", encoding="utf-8").read().strip())
        except Exception:
            return self.current_written

    def _write_hw_brightness(self, val: int) -> None:
        payload = f"{val}\n".encode("ascii")
        if self._fd_bri >= 0:
            os.pwrite(self._fd_bri, payload, 0)
        else:
            with open(BRI_PATH, "w", encoding="utf-8") as bf:
                bf.write(f"{val}\n")

    @staticmethod
    def _phase() -> str:
        lt = time.localtime()
        mins = lt.tm_hour * 60 + lt.tm_min
        if mins >= (22 * 60 + 30) or mins < (7 * 60):
            return "night"
        if mins >= (17 * 60 + 30):
            return "evening"
        return "day"

    def touch_level(self) -> int:
        ph = self._phase()
        if ph == "night":
            return max(3, int(round(self.day_level * 0.55)))
        if ph == "evening":
            return max(5, int(round(self.day_level * 0.78)))
        return max(5, self.day_level)

    def ambient_level(self) -> int:
        return 2 if self._phase() == "night" else 3

    def display_mode(self) -> str:
        now = time.monotonic()
        if self.forced_sleep:
            return "off"
        if now < self.alert_until or now < self.touch_until:
            return "interactive"
        if now < self.ambient_until:
            return "ambient"
        return "off"

    def is_awake(self) -> bool:
        return self.display_mode() != "off"

    def sync_room_wash(self, wash_active_30m: bool, wash_age_s: float = 0.0) -> str:
        now = time.monotonic()
        need_unblank = False
        with self._lock:
            if wash_active_30m:
                rem = max(0.0, self.AMBIENT_WASH_HOLD_S - max(0.0, float(wash_age_s)))
                if rem > 0:
                    if self.forced_sleep or self.current_written <= 0:
                        need_unblank = True
                    self.forced_sleep = False
                    self.ambient_until = now + rem
            else:
                if now >= self.touch_until and now >= self.alert_until:
                    self.ambient_until = 0.0
        if need_unblank:
            self.unblank_hw()
        self.apply_now()
        return self.display_mode()

    def wake(self, hold_s: Optional[float] = None, is_alert: bool = False, kind: str = "touch") -> int:
        now = time.monotonic()
        with self._lock:
            self.forced_sleep = False
            if is_alert or kind == "alert":
                self.alert_until = max(self.alert_until, now + max(10.0, float(hold_s or 45.0)))
                self.ambient_until = max(self.ambient_until, now + self.AMBIENT_WASH_HOLD_S)
            elif kind == "ambient":
                self.ambient_until = max(self.ambient_until, now + float(hold_s or self.AMBIENT_WASH_HOLD_S))
            else:
                self.touch_until = max(self.touch_until, now + float(hold_s or self.TOUCH_HOLD_S))
                self.ambient_until = max(self.ambient_until, now + self.AMBIENT_WASH_HOLD_S)
        self.unblank_hw()
        return self.apply_now(force=True)

    def enter_ambient_now(self) -> int:
        now = time.monotonic()
        with self._lock:
            self.forced_sleep = False
            self.touch_until = 0.0
            self.alert_until = 0.0
            self.ambient_until = max(self.ambient_until, now + self.AMBIENT_WASH_HOLD_S)
        self.unblank_hw()
        return self.apply_now(force=True)

    def sleep_now(self) -> int:
        with self._lock:
            self.forced_sleep = True
            self.touch_until = 0.0
            self.ambient_until = 0.0
            self.alert_until = 0.0
        return self.apply_now(force=True)

    def set_active_level(self, level: int) -> int:
        lvl = max(1, min(15, int(level)))
        with self._lock:
            self.day_level = max(2, lvl)
            self.manual_level = lvl
            self.forced_sleep = False
            self.touch_until = max(self.touch_until, time.monotonic() + self.TOUCH_HOLD_S)
        try:
            _ensure_state_dir()
            with open(BACKLIGHT_CFG_PATH, "w", encoding="utf-8") as cf:
                json.dump({"day_level": self.day_level}, cf)
        except Exception:
            pass
        self.unblank_hw()
        return self.apply_now(force=True)

    def brightness_pct(self) -> int:
        lvl = self.manual_level if self.manual_level is not None else self.day_level
        return max(7, min(100, int(round(lvl * 100.0 / 15.0))))

    def set_brightness_pct(self, pct: int) -> int:
        clamped = max(0, min(100, int(pct)))
        lvl = 1 if clamped <= 4 else max(1, min(15, int(round(clamped * 15.0 / 100.0))))
        self.set_active_level(lvl)
        return self.brightness_pct()

    def reset_default_brightness(self) -> int:
        with self._lock:
            self.day_level = DEFAULT_DAY_LEVEL
            self.manual_level = None
            self.forced_sleep = False
            self.touch_until = max(self.touch_until, time.monotonic() + self.TOUCH_HOLD_S)
        try:
            _ensure_state_dir()
            with open(BACKLIGHT_CFG_PATH, "w", encoding="utf-8") as cf:
                json.dump({"day_level": DEFAULT_DAY_LEVEL}, cf)
        except Exception:
            pass
        self.unblank_hw()
        self.apply_now(force=True)
        return self.brightness_pct()

    def _target(self, now: float) -> int:
        if now < self.alert_until:
            return 15
        if self.forced_sleep:
            return 0
        if now < self.touch_until:
            return self.manual_level if self.manual_level is not None else self.touch_level()
        if now < self.ambient_until:
            return self.ambient_level()
        self.manual_level = None
        return 0

    def apply_now(self, force: bool = False) -> int:
        now = time.monotonic()
        exited_interactive = False
        with self._lock:
            now_interactive = (not self.forced_sleep) and (now < self.touch_until or now < self.alert_until)
            if self._was_interactive and not now_interactive:
                exited_interactive = True
            self._was_interactive = now_interactive

            target = self._target(now)
            cur = self.current_written
            if not force and cur > target >= 0 and cur >= 0:
                target = cur - 1
            actual_hw = self.read_hw_brightness()
            if force or target != cur or (actual_hw >= 0 and actual_hw != target):
                try:
                    if target > 0 and os.path.exists(BL_POWER_PATH):
                        with open(BL_POWER_PATH, "w", encoding="utf-8") as pf:
                            pf.write("0\n")
                    self._write_hw_brightness(target)
                    self.current_written = target
                except Exception:
                    pass
            written_out = self.current_written

        if exited_interactive and "SLIDERS" in globals():
            try:
                SLIDERS.reset_to_default_pair()
            except Exception:
                pass
        return written_out


BL = BacklightManager()


class VolumeManager:
    """Zero-lag ALSA Speaker-Gain + PCM true-mute controller with 20..80% unmute clamp & soft chime."""

    def __init__(self) -> None:
        _ensure_state_dir()
        self._lock = threading.Lock()
        self.pct: int = 80
        self.muted: bool = False
        self.prev_pct: int = 80
        self._slide_origin_pct: int = 80
        self._last_beep_ts: float = 0.0
        ensure_soft_chime_wav()

        loaded = False
        try:
            if os.path.exists(VOLUME_CFG_PATH):
                cfg = json.load(open(VOLUME_CFG_PATH, "r", encoding="utf-8"))
                self.pct = max(0, min(100, int(cfg.get("pct", 80))))
                self.muted = bool(cfg.get("muted", self.pct == 0))
                self.prev_pct = max(20, min(80, int(cfg.get("prev_pct", self.pct or 80))))
                self._slide_origin_pct = self.prev_pct
                loaded = True
        except Exception:
            loaded = False

        if not loaded:
            try:
                out = subprocess.check_output(["amixer", "sget", "Speaker-Gain"], stderr=subprocess.DEVNULL, timeout=1.5).decode("utf-8", errors="ignore")
                m = re.search(r"\[(\d+)%\]", out)
                if m:
                    cur_p = max(0, min(100, int(m.group(1))))
                    self.pct = cur_p
                    self.muted = (cur_p == 0)
                    self.prev_pct = max(20, min(80, cur_p if cur_p > 0 else 80))
                    self._slide_origin_pct = self.prev_pct
            except Exception:
                pass
        else:
            self._apply_alsa_async(self.pct, self.muted)

    def _save(self) -> None:
        try:
            _ensure_state_dir()
            with open(VOLUME_CFG_PATH, "w", encoding="utf-8") as vf:
                json.dump({"pct": self.pct, "muted": self.muted, "prev_pct": self.prev_pct}, vf)
        except Exception:
            pass

    def _apply_alsa_async(self, pct: int, muted: bool) -> None:
        def _run() -> None:
            try:
                if muted or pct <= 0:
                    subprocess.call(["amixer", "-q", "sset", "Speaker-Gain", "0"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
                    subprocess.call(["amixer", "-q", "sset", "PCM", "0"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
                else:
                    sg = max(1, min(255, int(round(pct * 255.0 / 100.0))))
                    subprocess.call(["amixer", "-q", "sset", "PCM", "255"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
                    subprocess.call(["amixer", "-q", "sset", "Speaker-Gain", str(sg)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
            except Exception:
                pass

        threading.Thread(target=_run, daemon=True).start()

    def play_confirm_beep_async(self) -> None:
        now = time.monotonic()
        with self._lock:
            if self.muted or self.pct <= 0:
                return
            if (now - self._last_beep_ts) < 0.28:
                return
            self._last_beep_ts = now
            cur_pct = self.pct

        def _play() -> None:
            try:
                sg = max(1, min(255, int(round(cur_pct * 255.0 / 100.0))))
                subprocess.call(["amixer", "-q", "sset", "PCM", "255"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
                subprocess.call(["amixer", "-q", "sset", "Speaker-Gain", str(sg)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1.5)
                wav_p = ensure_soft_chime_wav()
                rc = subprocess.call(["aplay", "-q", "-D", "plug:dmix_48000", wav_p], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3.0)
                if rc != 0:
                    subprocess.call(["aplay", "-q", "-D", "default", wav_p], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3.0)
            except Exception:
                pass

        threading.Thread(target=_play, daemon=True).start()

    def note_slide_start(self) -> None:
        with self._lock:
            if (not self.muted) and self.pct > 0:
                self._slide_origin_pct = self.pct

    def set_pct(self, pct: int, *, is_final: bool = False, play_beep: bool = False) -> int:
        clamped = max(0, min(100, int(pct)))
        with self._lock:
            if clamped <= 0:
                if self._slide_origin_pct > 0:
                    self.prev_pct = max(20, min(80, self._slide_origin_pct))
                elif self.pct > 0:
                    self.prev_pct = max(20, min(80, self.pct))
                self.muted = True
                self.pct = 0
                eff = 0
                muted_now = True
            else:
                self.muted = False
                self.pct = clamped
                self.prev_pct = max(20, min(80, clamped))
                self._slide_origin_pct = clamped
                eff = clamped
                muted_now = False
            self._save()

        self._apply_alsa_async(eff, muted_now)
        if (play_beep or is_final) and not muted_now:
            self.play_confirm_beep_async()
        return eff

    def toggle_mute(self) -> int:
        with self._lock:
            if (not self.muted) and self.pct > 0:
                self.prev_pct = max(20, min(80, self.pct))
                self.muted = True
                self.pct = 0
                eff = 0
                muted_now = True
            else:
                restored = max(20, min(80, int(self.prev_pct or 50)))
                self.muted = False
                self.pct = restored
                self._slide_origin_pct = restored
                eff = restored
                muted_now = False
            self._save()

        self._apply_alsa_async(eff, muted_now)
        if not muted_now:
            self.play_confirm_beep_async()
        return eff

    def snapshot(self) -> Dict[str, Any]:
        with self._lock:
            return {
                "pct": 0 if self.muted else self.pct,
                "muted": self.muted,
                "prev_pct": self.prev_pct,
            }


VOL = VolumeManager()


class CapTouchSliderDriver:
    """Zero-lag `/dev/input/event1` (`brilliant_captouch` on `seat1`) 5-pair physical slider remapper."""

    def __init__(self, enabled_dispatch: bool = True) -> None:
        self.enabled_dispatch = enabled_dispatch
        self.invert_y = os.environ.get("NSPANEL_SLIDER_INVERT_Y", "0").strip() == "1"
        self.active_pair: int = 0
        self._pair_opt_until: float = 0.0
        self._lock = threading.Lock()
        self._seq = 0
        self._export: Dict[str, Dict[str, Any]] = {
            "left": {"touching": False, "sliding": False, "pct": 0, "raw_y": 0, "seq": 0, "ts": 0.0, "gesture": ""},
            "right": {"touching": False, "sliding": False, "pct": 0, "raw_y": 0, "seq": 0, "ts": 0.0, "gesture": ""},
        }

        self._cond = threading.Condition()
        self._pending_pct: Dict[str, Optional[int]] = {"left": None, "right": None}
        self._pending_final: Dict[str, bool] = {"left": False, "right": False}
        self._pending_cmd: Dict[str, Optional[Dict[str, Any]]] = {"left": None, "right": None}
        self._last_sent_ts: Dict[str, float] = {"left": 0.0, "right": 0.0}
        self._last_sent_pct: Dict[str, int] = {"left": -1, "right": -1}

        if self.enabled_dispatch:
            for side in ("left", "right"):
                threading.Thread(
                    target=self._dispatch_worker,
                    args=(side,),
                    name=f"Slider-Dispatch-{side}",
                    daemon=True,
                ).start()
            threading.Thread(target=self._pair_sync_loop, name="Slider-Pair-Sync", daemon=True).start()

    def set_active_pair(self, pair_idx: int) -> None:
        self.active_pair = max(0, min(MAX_PAIR_IDX, int(pair_idx)))
        self._pair_opt_until = time.monotonic() + 3.0

    def reset_to_default_pair(self) -> None:
        was_non_zero = (self.active_pair != 0)
        self.active_pair = 0
        self._pair_opt_until = time.monotonic() + 3.5
        if self.enabled_dispatch and was_non_zero:
            threading.Thread(
                target=self._post_hub_action,
                args=({"action": "set_slider_pair", "pair": 0, "panel": PANEL_ID},),
                daemon=True,
            ).start()

    def _pair_sync_loop(self) -> None:
        while True:
            time.sleep(2.2)
            try:
                if time.monotonic() < self._pair_opt_until:
                    continue
                req = urllib.request.Request(f"{HUB_URL}/v1/panel/state?panel={PANEL_ID}")
                with urllib.request.urlopen(req, timeout=2.0) as resp:
                    d = json.loads(resp.read().decode("utf-8", errors="ignore"))
                    if isinstance(d, dict) and isinstance(d.get("slider_pair"), int):
                        self.active_pair = max(0, min(MAX_PAIR_IDX, int(d["slider_pair"])))
            except Exception:
                pass

    def push_av_state_async(self) -> None:
        if not self.enabled_dispatch:
            return
        v_snap = VOL.snapshot()
        payload = {
            "action": "sync_panel_av",
            "panel": PANEL_ID,
            "brightness_pct": BL.brightness_pct(),
            "volume_pct": v_snap["pct"],
            "volume_muted": v_snap["muted"],
            "volume_prev_pct": v_snap["prev_pct"],
        }
        threading.Thread(target=self._post_hub_action, args=(payload,), daemon=True).start()

    def raw_to_pct(self, raw_y: int) -> int:
        val = max(0, min(1000, int(raw_y)))
        if self.invert_y:
            val = 1000 - val
        if val <= 45:
            return 0
        if val >= 955:
            return 100
        return max(1, min(99, int(round((val - 45) * 100.0 / 910.0))))

    def get_snapshot(self) -> Dict[str, Any]:
        now = time.monotonic()
        with self._lock:
            v_snap = VOL.snapshot()
            out: Dict[str, Any] = {
                "ok": True,
                "invert_y": self.invert_y,
                "pair": self.active_pair,
                "display_mode": BL.display_mode(),
                "brightness_pct": BL.brightness_pct(),
                "volume_pct": v_snap["pct"],
                "volume_muted": v_snap["muted"],
            }
            for side in ("left", "right"):
                st = dict(self._export[side])
                ts = float(st.get("ts") or 0.0)
                st["age_ms"] = int(round((now - ts) * 1000.0)) if ts > 0 else 999999
                out[side] = st
            return out

    def _update_export(
        self,
        side: str,
        *,
        touching: Optional[bool] = None,
        sliding: Optional[bool] = None,
        pct: Optional[int] = None,
        raw_y: Optional[int] = None,
        gesture: str = "",
    ) -> int:
        now = time.monotonic()
        with self._lock:
            self._seq += 1
            st = self._export[side]
            if touching is not None:
                st["touching"] = touching
            if sliding is not None:
                st["sliding"] = sliding
            if pct is not None:
                st["pct"] = max(0, min(100, int(pct)))
            if raw_y is not None:
                st["raw_y"] = int(raw_y)
            if gesture:
                st["gesture"] = gesture
            st["seq"] = self._seq
            st["ts"] = now
            return self._seq

    def _queue_pct(self, side: str, pct: int, is_final: bool) -> None:
        if not self.enabled_dispatch:
            return
        with self._cond:
            self._pending_pct[side] = max(0, min(100, int(pct)))
            if is_final:
                self._pending_final[side] = True
            self._cond.notify_all()

    def _queue_direct_cmd(self, side: str, payload: Dict[str, Any]) -> None:
        if not self.enabled_dispatch:
            return
        with self._cond:
            self._pending_pct[side] = None
            self._pending_final[side] = False
            self._pending_cmd[side] = payload
            self._cond.notify_all()

    def _post_hub_action(self, payload: Dict[str, Any]) -> Optional[Dict[str, Any]]:
        try:
            payload.setdefault("panel", PANEL_ID)
            raw = json.dumps(payload).encode("utf-8")
            req = urllib.request.Request(
                f"{HUB_URL}/v1/panel/action",
                data=raw,
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=2.5) as resp:
                return json.loads(resp.read().decode("utf-8", errors="replace"))
        except Exception:
            return None

    def _dispatch_worker(self, side: str) -> None:
        min_interval_s = 0.115
        while True:
            cmd_to_send: Optional[Dict[str, Any]] = None
            pct_to_send: Optional[int] = None
            is_final = False

            with self._cond:
                while self._pending_cmd[side] is None and self._pending_pct[side] is None:
                    self._cond.wait(timeout=2.0)

                if self._pending_cmd[side] is not None:
                    cmd_to_send = self._pending_cmd[side]
                    self._pending_cmd[side] = None
                elif self._pending_pct[side] is not None:
                    while (
                        self._pending_cmd[side] is None
                        and self._pending_pct[side] is not None
                        and (not self._pending_final[side])
                        and (time.monotonic() - self._last_sent_ts[side]) < min_interval_s
                    ):
                        wait_rem = min_interval_s - (time.monotonic() - self._last_sent_ts[side])
                        if wait_rem > 0:
                            self._cond.wait(timeout=wait_rem)
                    if self._pending_cmd[side] is not None:
                        cmd_to_send = self._pending_cmd[side]
                        self._pending_cmd[side] = None
                    else:
                        pct_to_send = self._pending_pct[side]
                        is_final = self._pending_final[side]
                        self._pending_pct[side] = None
                        self._pending_final[side] = False

            if cmd_to_send is not None:
                res = self._post_hub_action(cmd_to_send)
                self._last_sent_ts[side] = time.monotonic()
                if isinstance(res, dict) and isinstance(res.get("pct"), (int, float)):
                    new_pct = int(round(float(res["pct"])))
                    self._last_sent_pct[side] = new_pct
                    self._update_export(side, pct=new_pct, gesture="tap_applied")
            elif pct_to_send is not None:
                if (not is_final) and pct_to_send == self._last_sent_pct[side]:
                    continue
                self._last_sent_pct[side] = pct_to_send
                self._last_sent_ts[side] = time.monotonic()
                self._post_hub_action({"action": "set_pair_side", "side": side, "pct": pct_to_send, "final": bool(is_final)})


SLIDERS = CapTouchSliderDriver(enabled_dispatch=SLIDER_DISPATCH_ENABLED)


def _kmsg_unblank_watcher() -> None:
    """Fallback safety net if any kernel ioctl blanks MIPI-DSI directly outside sysfs."""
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
                    time.sleep(0.04)
                    BL.unblank_hw()
                    BL.apply_now(force=True)
        except Exception:
            time.sleep(2.0)
        finally:
            if fd >= 0:
                try:
                    os.close(fd)
                except Exception:
                    pass


def _input_wake_and_slider_watcher() -> None:
    """Watch Goodix LCD touch (/dev/input/event0) for wake & decode capacitive sliders (/dev/input/event1)."""
    ev_sz = INPUT_EVENT_STRUCT.size
    while True:
        fd0 = -1
        fd1 = -1
        try:
            if os.path.exists("/dev/input/event0"):
                fd0 = os.open("/dev/input/event0", os.O_RDONLY | os.O_NONBLOCK)
            if os.path.exists("/dev/input/event1"):
                fd1 = os.open("/dev/input/event1", os.O_RDONLY | os.O_NONBLOCK)
        except Exception:
            pass

        watch_fds = [fd for fd in (fd0, fd1) if fd >= 0]
        if not watch_fds:
            time.sleep(5.0)
            continue

        # Seed cur_slot from kernel EVIOCGABS(ABS_MT_SLOT=47) so Linux evdev ABS deduplication
        # never misroutes touches when the first touched slider matches the kernel's latched slot.
        cur_slot = 0
        if fd1 >= 0:
            try:
                abs_buf = bytearray(24)
                fcntl.ioctl(fd1, 0x80184540 + ABS_MT_SLOT, abs_buf)
                seeded_slot = struct.unpack("6i", abs_buf)[0]
                if 0 <= seeded_slot < 4:
                    cur_slot = seeded_slot
            except Exception:
                pass

        rem1 = b""
        slots: Dict[int, Dict[str, Any]] = {
            i: {
                "active": False,
                "sliding": False,
                "down_ts": 0.0,
                "down_y": 0,
                "cur_y": 0,
                "has_y": False,
                "just_pressed": False,
                "just_released": False,
            }
            for i in range(4)
        }
        last_tap_ts: Dict[str, float] = {"left": 0.0, "right": 0.0}
        last_wake = 0.0

        # On 2-gang Brilliant panels, MSP430FR2633 channel 1 is physical LEFT and channel 0 is physical RIGHT.
        swap_env = os.environ.get("NSPANEL_SLIDER_SWAP_SIDES", "auto").strip().lower()
        swap_sides = is_two_gang_panel() if swap_env == "auto" else (swap_env in ("1", "true", "yes"))

        def slot_to_side(s_idx: int) -> Optional[str]:
            if s_idx == 0:
                return "right" if swap_sides else "left"
            if s_idx == 1:
                return "left" if swap_sides else "right"
            return None

        try:
            while True:
                r, _, _ = select.select(watch_fds, [], [], 0.08)
                now = time.monotonic()

                if not r:
                    for s_idx in (0, 1):
                        st = slots[s_idx]
                        if st["active"] and (not st["sliding"]) and st["has_y"] and (now - st["down_ts"]) >= 0.175:
                            side = slot_to_side(s_idx)
                            if side:
                                st["sliding"] = True
                                pct = SLIDERS.raw_to_pct(st["cur_y"])
                                if SLIDERS.active_pair == SYSTEM_PAIR_IDX:
                                    if side == "left":
                                        pct = BL.set_brightness_pct(pct)
                                    else:
                                        pct = VOL.set_pct(pct, is_final=False)
                                    SLIDERS._update_export(side, touching=True, sliding=True, pct=pct, raw_y=st["cur_y"], gesture="slide")
                                    SLIDERS.push_av_state_async()
                                else:
                                    SLIDERS._update_export(side, touching=True, sliding=True, pct=pct, raw_y=st["cur_y"], gesture="slide")
                                    SLIDERS._queue_pct(side, pct, is_final=False)
                    BL.apply_now()
                    continue

                if fd0 >= 0 and fd0 in r:
                    try:
                        os.read(fd0, 4096)
                    except OSError:
                        pass
                    if (now - last_wake) > 0.35:
                        BL.wake(kind="touch")
                        last_wake = now

                if fd1 >= 0 and fd1 in r:
                    try:
                        chunk = os.read(fd1, 4096)
                    except OSError:
                        chunk = b""
                    if chunk:
                        if (now - last_wake) > 0.35:
                            BL.wake(kind="touch")
                            last_wake = now

                        data = rem1 + chunk
                        n_full = (len(data) // ev_sz) * ev_sz
                        rem1 = data[n_full:]
                        saw_mt_y = False

                        for off in range(0, n_full, ev_sz):
                            _sec, _usec, ev_type, ev_code, ev_val = INPUT_EVENT_STRUCT.unpack_from(data, off)

                            if ev_type == EV_ABS:
                                # On brilliant_captouch (1D vertical strips), ABS_MT_POSITION_X is always 0
                                # (the X coordinate on a 1D strip, NOT a slot index). Slot selection comes
                                # strictly from ABS_MT_SLOT (0x2f, seeded via EVIOCGABS).
                                if ev_code == ABS_MT_SLOT:
                                    if 0 <= ev_val < 4:
                                        cur_slot = ev_val
                                elif ev_code == ABS_MT_TRACKING_ID:
                                    st = slots[cur_slot]
                                    if ev_val >= 0:
                                        if not st["active"]:
                                            st["active"] = True
                                            st["sliding"] = False
                                            st["down_ts"] = now
                                            st["has_y"] = False
                                            st["just_pressed"] = True
                                            st["just_released"] = False
                                    else:
                                        if st["active"]:
                                            st["active"] = False
                                            st["just_released"] = True
                                elif ev_code == ABS_MT_POSITION_Y:
                                    saw_mt_y = True
                                    st = slots[cur_slot]
                                    st["cur_y"] = ev_val
                                    if not st["has_y"]:
                                        st["down_y"] = ev_val
                                        st["has_y"] = True
                                elif ev_code == ABS_Y:
                                    if not saw_mt_y:
                                        st = slots[cur_slot]
                                        st["cur_y"] = ev_val
                                        if not st["has_y"]:
                                            st["down_y"] = ev_val
                                            st["has_y"] = True

                            elif ev_type == EV_KEY and ev_code == BTN_TOUCH and ev_val == 0:
                                for s_idx in range(4):
                                    if slots[s_idx]["active"]:
                                        slots[s_idx]["active"] = False
                                        slots[s_idx]["just_released"] = True

                            elif ev_type == EV_SYN and ev_code == SYN_REPORT:
                                saw_mt_y = False
                                syn_now = time.monotonic()
                                for s_idx in (0, 1):
                                    side = slot_to_side(s_idx)
                                    if not side:
                                        continue
                                    st = slots[s_idx]

                                    if st["just_pressed"]:
                                        st["just_pressed"] = False
                                        if SLIDERS.active_pair == SYSTEM_PAIR_IDX and side == "right":
                                            VOL.note_slide_start()
                                        SLIDERS._update_export(side, touching=True, raw_y=st["cur_y"])

                                    if st["active"] and st["has_y"]:
                                        dy = abs(st["cur_y"] - st["down_y"])
                                        if (not st["sliding"]) and (dy >= 24 or (syn_now - st["down_ts"]) >= 0.175):
                                            st["sliding"] = True
                                        if st["sliding"]:
                                            pct = SLIDERS.raw_to_pct(st["cur_y"])
                                            if SLIDERS.active_pair == SYSTEM_PAIR_IDX:
                                                if side == "left":
                                                    pct = BL.set_brightness_pct(pct)
                                                else:
                                                    pct = VOL.set_pct(pct, is_final=False)
                                                SLIDERS._update_export(side, touching=True, sliding=True, pct=pct, raw_y=st["cur_y"], gesture="slide")
                                            else:
                                                SLIDERS._update_export(side, touching=True, sliding=True, pct=pct, raw_y=st["cur_y"], gesture="slide")
                                                SLIDERS._queue_pct(side, pct, is_final=False)

                                    if st["just_released"]:
                                        st["just_released"] = False
                                        was_sliding = st["sliding"]
                                        st["sliding"] = False
                                        held_s = syn_now - st["down_ts"]

                                        if was_sliding:
                                            pct = SLIDERS.raw_to_pct(st["cur_y"])
                                            if SLIDERS.active_pair == SYSTEM_PAIR_IDX:
                                                if side == "left":
                                                    pct = BL.set_brightness_pct(pct)
                                                else:
                                                    pct = VOL.set_pct(pct, is_final=True)
                                                SLIDERS._update_export(side, touching=False, sliding=False, pct=pct, raw_y=st["cur_y"], gesture="slide_end")
                                                SLIDERS.push_av_state_async()
                                            else:
                                                SLIDERS._update_export(side, touching=False, sliding=False, pct=pct, raw_y=st["cur_y"], gesture="slide_end")
                                                SLIDERS._queue_pct(side, pct, is_final=True)
                                        elif held_s < 0.48:
                                            if (syn_now - last_tap_ts[side]) <= 0.34:
                                                last_tap_ts[side] = 0.0
                                                if SLIDERS.active_pair == SYSTEM_PAIR_IDX:
                                                    eff_p = BL.set_brightness_pct(100) if side == "left" else VOL.set_pct(100, is_final=True)
                                                    SLIDERS._update_export(side, touching=False, sliding=False, pct=eff_p, raw_y=st["cur_y"], gesture="double_tap")
                                                    SLIDERS.push_av_state_async()
                                                else:
                                                    SLIDERS._update_export(side, touching=False, sliding=False, pct=100, raw_y=st["cur_y"], gesture="double_tap")
                                                    SLIDERS._queue_direct_cmd(side, {"action": "set_pair_side", "side": side, "pct": 100})
                                            else:
                                                last_tap_ts[side] = syn_now
                                                if SLIDERS.active_pair == SYSTEM_PAIR_IDX:
                                                    eff_p = BL.reset_default_brightness() if side == "left" else VOL.toggle_mute()
                                                    SLIDERS._update_export(side, touching=False, sliding=False, pct=eff_p, raw_y=st["cur_y"], gesture="tap_applied")
                                                    SLIDERS.push_av_state_async()
                                                else:
                                                    SLIDERS._update_export(side, touching=False, sliding=False, raw_y=st["cur_y"], gesture="single_tap")
                                                    SLIDERS._queue_direct_cmd(side, {"action": "toggle_pair_side", "side": side})
                                        else:
                                            SLIDERS._update_export(side, touching=False, sliding=False)
        except Exception:
            pass
        finally:
            for fd in (fd0, fd1):
                if fd >= 0:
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
        time.sleep(0.35)
        release_sysfs_guards()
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
        if self.path.startswith("/sliders"):
            self._send_json(200, SLIDERS.get_snapshot())
            return
        if self.path.startswith("/health"):
            v_snap = VOL.snapshot()
            mode_now = BL.display_mode()
            self._send_json(
                200,
                {
                    "ok": True,
                    "panel": PANEL_ID,
                    "hub_url": HUB_URL,
                    "awake": mode_now != "off",
                    "interactive": mode_now == "interactive",
                    "display_mode": mode_now,
                    "brightness": BL.read_hw_brightness(),
                    "active_level": BL.active_brightness,
                    "brightness_pct": BL.brightness_pct(),
                    "touch_level": BL.touch_level(),
                    "phase": BL._phase(),
                    "off": mode_now == "off",
                    "volume_pct": v_snap["pct"],
                    "volume_muted": v_snap["muted"],
                    "volume_prev_pct": v_snap["prev_pct"],
                    "slider_pair": SLIDERS.active_pair,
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
            alert = bool(body.get("alert", False))
            kind = "alert" if alert else str(body.get("kind") or "touch")
            hold = body.get("hold_s")
            cur = BL.wake(hold_s=float(hold) if hold else None, is_alert=alert, kind=kind)
            self._send_json(200, {"ok": True, "brightness": cur, "awake": BL.is_awake(), "display_mode": BL.display_mode()})
            return
        if self.path.startswith("/ambient_sync"):
            mode_out = BL.sync_room_wash(
                bool(body.get("wash_active", False)),
                float(body.get("wash_age_s") or 0.0),
            )
            self._send_json(200, {"ok": True, "display_mode": mode_out, "brightness": BL.read_hw_brightness(), "slider_pair": SLIDERS.active_pair})
            return
        if self.path.startswith("/brightness"):
            cur = BL.set_active_level(int(body.get("level", 8)))
            self._send_json(200, {"ok": True, "brightness": cur, "brightness_pct": BL.brightness_pct()})
            return
        if self.path.startswith("/ambient_now"):
            cur = BL.enter_ambient_now()
            self._send_json(200, {"ok": True, "brightness": cur, "display_mode": BL.display_mode(), "slider_pair": SLIDERS.active_pair})
            return
        if self.path.startswith("/sleep"):
            cur = BL.sleep_now()
            self._send_json(200, {"ok": True, "brightness": cur})
            return
        if self.path.startswith("/sliders_cfg"):
            if "invert_y" in body:
                SLIDERS.invert_y = bool(body["invert_y"])
            if "pair" in body:
                SLIDERS.set_active_pair(int(body["pair"]))
            self._send_json(200, SLIDERS.get_snapshot())
            return
        if self.path.startswith("/panel_av"):
            op = str(body.get("op") or "").strip().lower()
            if op == "reset_bright":
                bp = BL.reset_default_brightness()
                SLIDERS._update_export("left", pct=bp, gesture="tap_applied")
            elif op == "set_bright_pct":
                bp = BL.set_brightness_pct(int(body.get("pct", 53)))
                SLIDERS._update_export("left", pct=bp, gesture="slide_end")
            elif op == "toggle_mute":
                vp = VOL.toggle_mute()
                SLIDERS._update_export("right", pct=vp, gesture="tap_applied")
            elif op == "set_vol_pct":
                if bool(body.get("start", False)):
                    VOL.note_slide_start()
                commit = bool(body.get("commit", True))
                vp = VOL.set_pct(int(body.get("pct", 50)), is_final=commit, play_beep=commit)
                SLIDERS._update_export("right", pct=vp, gesture="slide_end" if commit else "slide")
            SLIDERS.push_av_state_async()
            v_snap = VOL.snapshot()
            self._send_json(
                200,
                {
                    "ok": True,
                    "brightness_pct": BL.brightness_pct(),
                    "active_level": BL.active_brightness,
                    "volume_pct": v_snap["pct"],
                    "volume_muted": v_snap["muted"],
                    "volume_prev_pct": v_snap["prev_pct"],
                },
            )
            return
        if self.path.startswith("/stock_ui"):
            restore_stock_ui_async()
            self._send_json(200, {"ok": True, "restoring_stock_ui": True})
            return
        self._send_json(404, {"ok": False})


def _handle_sigterm(signum: int, _frame: object) -> None:
    release_sysfs_guards()
    sys.exit(0)


def main() -> None:
    signal.signal(signal.SIGTERM, _handle_sigterm)
    signal.signal(signal.SIGINT, _handle_sigterm)
    threading.Thread(target=_kmsg_unblank_watcher, name="Kmsg-Unblank", daemon=True).start()
    threading.Thread(target=_input_wake_and_slider_watcher, name="Input-Wake-Sliders", daemon=True).start()
    srv = ThreadingHTTPServer(("127.0.0.1", 8765), Handler)
    try:
        srv.serve_forever()
    finally:
        release_sysfs_guards()


if __name__ == "__main__":
    main()
