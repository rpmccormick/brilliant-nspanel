#!/usr/bin/env python3
"""Unified Wall OS LAN Hub — Config-Driven State, 5-Pair Slider Remap, 720p Camera Proxy & NSPanel Pro Web Host.

Why run a lightweight LAN hub instead of putting Home Assistant tokens on wall switches?
1. Zero credentials (`HA_TOKEN`) are ever stored on in-wall IoT hardware.
2. 4K/2K RTSP/Protect camera snapshots (1–2 MB JPEGs) are downscaled in RAM to crisp 720px frames
   (~45–120 KB) in <5 ms, saving ~95% Wi-Fi/CPU decode load on Brilliant's dual-core ARMv7 i.MX6 SoC
   and enabling 3.5 FPS fullscreen motion/doorbell camera takeovers.
3. Drives both rooted Brilliant panels (1G–4G native QtQuick/EglFS) and SONOFF NSPanel Pro (`480x480`
   Android WebView at `GET /v1/panel/ui?panel=nspro`) from one unified `config/hub_config.json`.

Usage:
    export HA_URL="http://homeassistant.local:8123"
    export HA_TOKEN="eyJ..."
    python3 hub/nspanel_hub.py --config config/hub_config.json --port 8790
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import io
import json
import os
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from PIL import Image, ImageOps

REPO_ROOT = Path(__file__).resolve().parent.parent
WEB_UI_HTML_PATH = REPO_ROOT / "nspro" / "panel_web_v2.html"
PHOTO_EXTS = {".jpg", ".jpeg", ".png", ".webp"}


def _pct_from_bri(attrs: Dict[str, Any], state_str: str) -> int:
    if state_str != "on":
        return 0
    bri = attrs.get("brightness")
    if bri is None:
        return 100
    try:
        return max(1, min(100, int(round(float(bri) * 100.0 / 255.0))))
    except Exception:
        return 100


def _safe_int(val: Any, default: int = 0) -> int:
    try:
        return int(round(float(val)))
    except Exception:
        return default


def _safe_float(val: Any, default: float = 0.0) -> float:
    try:
        return float(val)
    except Exception:
        return default


def _parse_ha_iso_ts(iso_str: Any) -> float:
    s = str(iso_str or "").strip()
    if not s:
        return 0.0
    try:
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        return datetime.datetime.fromisoformat(s).timestamp()
    except Exception:
        return 0.0


class NSPanelHub:
    def __init__(self, config_path: Path) -> None:
        self.cfg: Dict[str, Any] = json.loads(config_path.read_text(encoding="utf-8"))
        self.ha_url = str(os.environ.get("HA_URL") or self.cfg.get("ha_url") or "http://homeassistant.local:8123").rstrip("/")
        self.ha_token = os.environ.get("HA_TOKEN", "").strip().strip("\"'")
        self.poll_interval_s = max(0.3, float(self.cfg.get("poll_interval_s", 0.65)))
        self.ambient_wash_timeout_s = max(60.0, float(self.cfg.get("ambient_wash_timeout_s", 1800.0)))

        self._lock = threading.Lock()
        self._states: Dict[str, Dict[str, Any]] = {}
        self._slider_pair: Dict[str, int] = {}
        self._panel_av: Dict[str, Dict[str, Any]] = {}
        self._seeded_events = False
        self._seen_event_vals: Dict[str, str] = {}
        self._alert_seq = 0
        self._active_alert: Dict[str, Any] = {
            "active": False,
            "cam": "",
            "label": "",
            "urgent": False,
            "seq": 0,
            "expires_ts": 0.0,
        }
        self._last_voice: Dict[str, str] = {"transcript": "", "reply": ""}

        self._cam_lock = threading.Lock()
        self._cam_cache: Dict[str, Tuple[float, bytes]] = {}
        self._photo_files = self._scan_photos()
        self._photo_cache: Dict[str, bytes] = {}
        self._allowed_entities = self._collect_allowed_entities()

        threading.Thread(target=self._poll_loop, name="NSPanel-HA-Poller", daemon=True).start()

    def _scan_photos(self) -> List[Path]:
        raw_dir = str(os.environ.get("WALL_PHOTOS_DIR") or self.cfg.get("photos_dir") or "").strip()
        if not raw_dir:
            return []
        p = Path(raw_dir)
        if not p.is_dir():
            return []
        files = [f for f in sorted(p.rglob("*")) if f.is_file() and f.suffix.lower() in PHOTO_EXTS]
        return files

    def _collect_allowed_entities(self) -> set[str]:
        allowed: set[str] = set()
        for key in ("porch_boost_entities", "all_off_entities"):
            for eid in self.cfg.get(key) or []:
                if eid:
                    allowed.add(str(eid))
        crown = self.cfg.get("crown") or {}
        for k in ("front_lock_entity", "back_lock_entity", "ev_lock_entity"):
            if crown.get(k):
                allowed.add(str(crown[k]))
        shades = self.cfg.get("shades") or {}
        if shades.get("entity_id"):
            allowed.add(str(shades["entity_id"]))
        for item in shades.get("items") or []:
            if item.get("entity_id"):
                allowed.add(str(item["entity_id"]))
        for t in self.cfg.get("house_tiles") or []:
            if t.get("entity_id"):
                allowed.add(str(t["entity_id"]))
        for pair in self.cfg.get("slider_pairs") or []:
            for side in ("left", "right"):
                sc = pair.get(side) or {}
                for eid in sc.get("entity_ids") or []:
                    allowed.add(str(eid))
                if sc.get("virtual_slider_entity"):
                    allowed.add(str(sc["virtual_slider_entity"]))
        for pcfg in (self.cfg.get("panels") or {}).values():
            if pcfg.get("media_player_entity"):
                allowed.add(str(pcfg["media_player_entity"]))
            for hkey in ("hero_left", "hero_right"):
                h = pcfg.get(hkey) or {}
                if h.get("entity_id"):
                    allowed.add(str(h["entity_id"]))
                if h.get("select_entity"):
                    allowed.add(str(h["select_entity"]))
            np = pcfg.get("nspro_pair") or {}
            for side in ("left", "right"):
                for eid in (np.get(side) or {}).get("entity_ids") or []:
                    allowed.add(str(eid))
            for sc in pcfg.get("scenes") or []:
                for eid in sc.get("entity_ids") or []:
                    allowed.add(str(eid))
            for t in pcfg.get("tiles") or []:
                if t.get("entity_id"):
                    allowed.add(str(t["entity_id"]))
            for eid in pcfg.get("media_off_entities") or []:
                allowed.add(str(eid))
        return allowed

    def _ha_request(self, path: str, payload: Optional[Dict[str, Any]] = None, timeout: float = 4.0) -> Any:
        if not self.ha_token:
            raise RuntimeError("HA_TOKEN environment variable is required")
        url = f"{self.ha_url}{path}"
        headers = {
            "Authorization": f"Bearer {self.ha_token}",
            "Content-Type": "application/json",
        }
        data = json.dumps(payload).encode("utf-8") if payload is not None else None
        req = urllib.request.Request(url, data=data, headers=headers, method="POST" if data is not None else "GET")
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            if "application/json" in resp.headers.get("Content-Type", ""):
                return json.loads(raw.decode("utf-8", errors="replace"))
            return raw

    def _ha_service(self, domain: str, service: str, data: Dict[str, Any]) -> bool:
        try:
            self._ha_request(f"/api/services/{domain}/{service}", payload=data, timeout=4.0)
            return True
        except Exception:
            return False

    def _ha_service_async(self, domain: str, service: str, data: Dict[str, Any]) -> None:
        threading.Thread(target=self._ha_service, args=(domain, service, data), daemon=True).start()

    def _poll_loop(self) -> None:
        while True:
            try:
                rows = self._ha_request("/api/states", timeout=3.5)
                if isinstance(rows, list):
                    by_id = {r["entity_id"]: r for r in rows if r.get("entity_id")}
                    self._evaluate_states(by_id)
            except Exception:
                pass
            time.sleep(self.poll_interval_s)

    def _evaluate_states(self, by_id: Dict[str, Dict[str, Any]]) -> None:
        now = time.time()
        triggers: List[Dict[str, Any]] = list(self.cfg.get("motion_triggers") or [])

        with self._lock:
            self._states = by_id
            if not self._seeded_events:
                for tr in triggers:
                    if tr.get("type") == "event":
                        eid = str(tr.get("entity_id") or "")
                        self._seen_event_vals[eid] = str((by_id.get(eid) or {}).get("state") or "")
                self._seeded_events = True

            chosen: Optional[Dict[str, Any]] = None
            edge_hit = False
            for tr in triggers:
                eid = str(tr.get("entity_id") or "")
                st_val = str((by_id.get(eid) or {}).get("state") or "")
                if tr.get("type") == "event":
                    prev = self._seen_event_vals.get(eid, st_val)
                    self._seen_event_vals[eid] = st_val
                    if st_val and st_val not in ("unknown", "unavailable") and st_val != prev:
                        edge_hit = True
                        if chosen is None or tr.get("urgent"):
                            chosen = tr
                else:
                    if st_val.lower() == "on" and chosen is None:
                        chosen = tr

            if chosen is not None:
                cam = str(chosen.get("camera") or "")
                lbl = str(chosen.get("label") or "CAMERA MOTION").upper()
                urg = bool(chosen.get("urgent", False))
                hold_s = float(chosen.get("hold_s", 35.0 if urg else 28.0))
                was_active = self._active_alert.get("active", False) and now < float(self._active_alert.get("expires_ts", 0.0))
                if not was_active or self._active_alert.get("cam") != cam or edge_hit:
                    self._alert_seq += 1
                self._active_alert = {
                    "active": True,
                    "cam": cam,
                    "label": lbl,
                    "urgent": urg,
                    "seq": self._alert_seq,
                    "expires_ts": max(float(self._active_alert.get("expires_ts", 0.0)), now + hold_s),
                }
            elif self._active_alert.get("active") and now >= float(self._active_alert.get("expires_ts", 0.0)):
                self._active_alert["active"] = False

    def trigger_test_motion(self, cam: str, label: str = "", seconds: float = 25.0) -> Dict[str, Any]:
        cams = self.cfg.get("cameras") or {}
        slug = cam if cam in cams else (next(iter(cams.keys()), "doorbell"))
        now = time.time()
        with self._lock:
            self._alert_seq += 1
            self._active_alert = {
                "active": True,
                "cam": slug,
                "label": (label or f"{cams.get(slug, {}).get('title', slug)} MOTION").upper(),
                "urgent": "DOORBELL" in (label or "").upper(),
                "seq": self._alert_seq,
                "expires_ts": now + max(5.0, min(120.0, seconds)),
            }
            return dict(self._active_alert)

    def _ent(self, eid: str) -> Tuple[str, Dict[str, Any], float]:
        if not eid:
            return "off", {}, 0.0
        row = self._states.get(eid) or {}
        ts = _parse_ha_iso_ts(row.get("last_changed") or row.get("last_updated"))
        return str(row.get("state") or "off"), dict(row.get("attributes") or {}), ts

    def _serialize_tile(self, t: Dict[str, Any]) -> Dict[str, Any]:
        eid = str(t.get("entity_id") or "")
        st, at, _ = self._ent(eid)
        is_on = st == "on"
        return {
            "title": str(t.get("title") or eid),
            "entity_id": eid,
            "on": is_on,
            "pct": _pct_from_bri(at, st),
            "accent": str(t.get("accent") or "#F59E0B"),
            "icon": str(t.get("icon") or "bulb"),
        }

    def _serialize_slider_side(self, sc: Dict[str, Any], panel_av: Dict[str, Any]) -> Dict[str, Any]:
        if sc.get("is_system"):
            is_vol = "vol" in str(sc.get("key") or "").lower()
            pct = _safe_int(panel_av.get("volume_pct", 80) if is_vol else panel_av.get("brightness_pct", 53))
            muted = bool(panel_av.get("volume_muted", False)) if is_vol else False
            return {
                "key": str(sc.get("key") or "system"),
                "name": str(sc.get("name") or "SYSTEM"),
                "flat": str(sc.get("flat") or sc.get("name") or "SYSTEM").replace("\n", " "),
                "color": str(sc.get("color") or "#FBBF24"),
                "is_system": True,
                "is_cover": False,
                "on": (not muted) and pct > 0,
                "pct": 0 if muted else pct,
                "muted": muted,
            }

        is_cover = bool(sc.get("is_cover", False))
        closed_pos = _safe_int(sc.get("closed_position", 0))
        pcts: List[int] = []
        any_on = False
        for eid in sc.get("entity_ids") or []:
            st, at, _ = self._ent(str(eid))
            if is_cover or str(eid).startswith("cover."):
                is_cover = True
                raw_pos = _safe_int(at.get("current_position", 100 if st == "open" else 0))
                if raw_pos > closed_pos:
                    span = max(1, 100 - closed_pos)
                    ui_p = max(1, min(100, int(round((raw_pos - closed_pos) * 100.0 / span))))
                    pcts.append(ui_p)
                    any_on = True
            else:
                if st == "on":
                    any_on = True
                    pcts.append(_pct_from_bri(at, st))

        return {
            "key": str(sc.get("key") or "lights"),
            "name": str(sc.get("name") or "LIGHTS"),
            "flat": str(sc.get("flat") or sc.get("name") or "LIGHTS").replace("\n", " "),
            "color": str(sc.get("color") or "#F59E0B"),
            "is_system": False,
            "is_cover": is_cover,
            "on": any_on,
            "pct": max(pcts) if pcts else 0,
            "muted": False,
        }

    def _compute_wash_status(self, pcfg: Dict[str, Any], now: float) -> Tuple[bool, float]:
        wash_eids = list(pcfg.get("wash_motion_entities") or [])
        if pcfg.get("pir_motion_entity") and pcfg["pir_motion_entity"] not in wash_eids:
            wash_eids.append(pcfg["pir_motion_entity"])
        if not wash_eids:
            return True, 0.0
        best_age: Optional[float] = None
        for eid in wash_eids:
            st, _, chg_ts = self._ent(str(eid))
            if st == "on":
                return True, 0.0
            if chg_ts > 0:
                age = max(0.0, now - chg_ts)
                if best_age is None or age < best_age:
                    best_age = age
        if best_age is None:
            return False, self.ambient_wash_timeout_s + 1.0
        return (best_age < self.ambient_wash_timeout_s), round(best_age, 1)

    def _configured_pairs_for_panel(self, pcfg: Dict[str, Any]) -> List[Dict[str, Any]]:
        base_pairs = [dict(p) for p in (self.cfg.get("slider_pairs") or [])]
        if pcfg.get("nspro_pair") and base_pairs:
            np = pcfg["nspro_pair"]
            p0 = dict(base_pairs[0])
            if np.get("left"):
                p0["left"] = np["left"]
            if np.get("right"):
                p0["right"] = np["right"]
            base_pairs[0] = p0
        return base_pairs

    def get_panel_state(self, panel_id: str) -> Dict[str, Any]:
        panels = self.cfg.get("panels") or {}
        pcfg = panels.get(panel_id) or next(iter(panels.values()), {})
        now = time.time()

        with self._lock:
            wx_st, wx_at, _ = self._ent(str(self.cfg.get("weather_entity") or ""))
            pir_st, _, _ = self._ent(str(pcfg.get("pir_motion_entity") or ""))
            wash_active, wash_age_s = self._compute_wash_status(pcfg, now)

            crown_cfg = self.cfg.get("crown") or {}
            fl_eid = str(crown_cfg.get("front_lock_entity") or self.cfg.get("lock_entity") or "")
            bl_eid = str(crown_cfg.get("back_lock_entity") or "")
            dc_eid = str(crown_cfg.get("door_contact_entity") or self.cfg.get("door_contact_entity") or "")
            ev_bat_eid = str(crown_cfg.get("ev_battery_entity") or "")
            ev_lk_eid = str(crown_cfg.get("ev_lock_entity") or "")
            ev_pl_eid = str(crown_cfg.get("ev_plugged_entity") or "")

            fl_st, _, _ = self._ent(fl_eid)
            bl_st, _, _ = self._ent(bl_eid)
            dc_st, _, _ = self._ent(dc_eid)
            ev_bat_st, _, _ = self._ent(ev_bat_eid)
            ev_lk_st, _, _ = self._ent(ev_lk_eid)
            ev_pl_st, _, _ = self._ent(ev_pl_eid)

            front_locked = (fl_st == "locked") if fl_eid else True
            back_locked = (bl_st == "locked") if bl_eid else True
            door_open = (dc_st == "on") if dc_eid else False
            has_ev = bool(ev_bat_eid) and ev_bat_st not in ("unknown", "unavailable", "off", "")
            ev_pct = max(0, min(100, _safe_int(ev_bat_st, 0))) if has_ev else 0
            ev_locked = (ev_lk_st == "locked") if ev_lk_eid else True
            ev_plugged = (ev_pl_st == "on") if ev_pl_eid else False

            util_cfg = self.cfg.get("utilities") or {}
            tou_st, _, _ = self._ent(str(util_cfg.get("tou_tier_entity") or ""))
            pwr_st, _, _ = self._ent(str(util_cfg.get("power_watts_entity") or ""))
            ups_st, _, _ = self._ent(str(util_cfg.get("ups_battery_entity") or ""))
            wgpm_st, _, _ = self._ent(str(util_cfg.get("water_gpm_entity") or ""))
            wgal_st, _, _ = self._ent(str(util_cfg.get("water_today_gal_entity") or ""))
            wleak_st, _, _ = self._ent(str(util_cfg.get("water_leak_entity") or ""))

            water_leak = (wleak_st == "on") if util_cfg.get("water_leak_entity") else False
            water_gpm = round(_safe_float(wgpm_st, 0.0), 2) if util_cfg.get("water_gpm_entity") else 0.0

            if water_leak:
                left_text, left_alert, crown_urgent = "WATER", True, True
            elif door_open or not front_locked:
                left_text, left_alert, crown_urgent = "FRONT", True, door_open
            elif bl_eid and not back_locked:
                left_text, left_alert, crown_urgent = "BACK", True, False
            elif water_gpm >= 0.15:
                left_text, left_alert, crown_urgent = "WATER", True, False
            else:
                left_text, left_alert, crown_urgent = "✓", False, False

            if has_ev:
                right_text = f"{ev_pct}%"
                right_alert = bool(ev_lk_eid) and (not ev_locked)
            else:
                right_text = "LOCKED" if (front_locked and back_locked) else "UNLOCK"
                right_alert = not (front_locked and back_locked)

            thermostats_out: List[Dict[str, Any]] = []
            t_cfgs = list(self.cfg.get("thermostats") or [])
            if not t_cfgs and self.cfg.get("climate_entity"):
                t_cfgs = [{
                    "id": "main",
                    "title": "Thermostat",
                    "entity_id": self.cfg["climate_entity"],
                    "min_temp": self.cfg.get("climate_min_temp", 64),
                    "max_temp": self.cfg.get("climate_max_temp", 78),
                }]
            for idx, tc in enumerate(t_cfgs):
                c_eid = str(tc.get("entity_id") or "")
                c_st, c_at, _ = self._ent(c_eid)
                h_st, _, _ = self._ent(str(tc.get("humidity_entity") or ""))
                thermostats_out.append({
                    "id": str(tc.get("id") or f"t{idx}"),
                    "title": str(tc.get("title") or f"Zone {idx + 1}"),
                    "entity_id": c_eid,
                    "enabled": bool(c_eid),
                    "mode": c_st if c_st not in ("unknown", "unavailable") else "heat",
                    "current": _safe_int(c_at.get("current_temperature", 70), 70),
                    "target": _safe_int(c_at.get("temperature", c_at.get("target_temp_low", 70)), 70),
                    "action": str(c_at.get("hvac_action") or c_st or "idle"),
                    "humidity": _safe_int(h_st, _safe_int(c_at.get("current_humidity", 0), 0)),
                    "min_temp": _safe_int(tc.get("min_temp", 62), 62),
                    "max_temp": _safe_int(tc.get("max_temp", 80), 80),
                })

            shades_cfg = self.cfg.get("shades") or {}
            sh_eid = str(shades_cfg.get("entity_id") or "")
            sh_st, sh_at, _ = self._ent(sh_eid)
            sh_items_out = []
            for item in shades_cfg.get("items") or []:
                ist, iat, _ = self._ent(str(item.get("entity_id") or ""))
                sh_items_out.append({
                    "id": str(item.get("id") or ""),
                    "title": str(item.get("title") or "Shade"),
                    "entity_id": str(item.get("entity_id") or ""),
                    "pos": _safe_int(iat.get("current_position", 100 if ist == "open" else 0)),
                })

            porch_ents = self.cfg.get("porch_boost_entities") or []
            porch_on = any(self._ent(str(e))[0] == "on" for e in porch_ents)

            hl_cfg = pcfg.get("hero_left") or {}
            hl_st, hl_at, _ = self._ent(str(hl_cfg.get("entity_id") or ""))
            hr_cfg = pcfg.get("hero_right") or {}
            hr_st, _, _ = self._ent(str(hr_cfg.get("entity_id") or ""))
            hr_sel_st, _, _ = self._ent(str(hr_cfg.get("select_entity") or ""))

            mp_eid = str(pcfg.get("media_player_entity") or "")
            mp_st, mp_at, _ = self._ent(mp_eid)

            panel_av = dict(self._panel_av.get(panel_id) or {"brightness_pct": 53, "volume_pct": 80, "volume_muted": False})
            raw_pairs = self._configured_pairs_for_panel(pcfg)
            cur_pair = max(0, min(max(0, len(raw_pairs) - 1), int(self._slider_pair.get(panel_id, 0))))
            pairs_out = []
            for idx, pr in enumerate(raw_pairs):
                pairs_out.append({
                    "idx": idx,
                    "is_system": bool(pr.get("is_system", False)),
                    "left": self._serialize_slider_side(pr.get("left") or {}, panel_av),
                    "right": self._serialize_slider_side(pr.get("right") or {}, panel_av),
                })

            scenes_out = [
                {
                    "id": str(s.get("id") or "scene"),
                    "label": str(s.get("label") or "Scene"),
                    "accent": str(s.get("accent") or "#38BDF8"),
                }
                for s in (pcfg.get("scenes") or [])
            ]
            tiles_out = [self._serialize_tile(t) for t in (pcfg.get("tiles") or [])]
            house_tiles_out = [self._serialize_tile(t) for t in (self.cfg.get("house_tiles") or [])]
            alert_copy = dict(self._active_alert)
            voice_copy = dict(self._last_voice)

        rem_s = max(0, int(round(float(alert_copy.get("expires_ts", 0.0)) - now)))
        if rem_s <= 0:
            alert_copy["active"] = False
        alert_copy["remaining_s"] = rem_s

        cams_out = [
            {
                "slug": slug,
                "title": str(c.get("title") or slug),
                "portrait": bool(c.get("portrait_crop_fill", False)),
            }
            for slug, c in (self.cfg.get("cameras") or {}).items()
        ]
        t0 = thermostats_out[0] if thermostats_out else {
            "enabled": False, "current": 70, "target": 70, "action": "idle", "min_temp": 64, "max_temp": 78
        }
        lt = time.localtime()
        is_night_wx = "night" in wx_st.lower() or lt.tm_hour >= 19 or lt.tm_hour < 6

        return {
            "ok": True,
            "panel": panel_id,
            "badge": str(pcfg.get("badge") or panel_id.upper()),
            "layout": str(pcfg.get("layout") or "living"),
            "auto_motion_popup": bool(pcfg.get("auto_motion_popup", False)),
            "default_camera": str(pcfg.get("default_camera") or (cams_out[0]["slug"] if cams_out else "")),
            "clock_time": time.strftime("%I:%M %p").lstrip("0"),
            "clock_short": time.strftime("%I:%M").lstrip("0"),
            "clock_date": time.strftime("%a, %b %d").upper().replace(" 0", " "),
            "weather": {
                "temp": wx_at.get("temperature", "--"),
                "condition": wx_st.replace("_", " ").replace("-", " ").title(),
                "is_night": is_night_wx,
            },
            "crown": {
                "left_text": left_text,
                "left_alert": left_alert,
                "right_text": right_text,
                "right_alert": right_alert,
                "urgent": crown_urgent or bool(alert_copy.get("active") and alert_copy.get("urgent")),
                "has_front_lock": bool(fl_eid),
                "front_locked": front_locked,
                "has_back_lock": bool(bl_eid),
                "back_locked": back_locked,
                "door_open": door_open,
                "has_ev": has_ev,
                "ev_pct": ev_pct,
                "ev_locked": ev_locked,
                "ev_plugged": ev_plugged,
            },
            "climate": t0,
            "thermostats": thermostats_out,
            "utilities": {
                "has_power": bool(util_cfg.get("power_watts_entity") or util_cfg.get("ups_battery_entity")),
                "tou_tier": tou_st if tou_st not in ("unknown", "unavailable", "off", "") else "Normal",
                "power_watts": _safe_int(pwr_st, 0),
                "ups_pct": _safe_int(ups_st, 100),
                "has_water": bool(util_cfg.get("water_gpm_entity") or util_cfg.get("water_today_gal_entity")),
                "water_gpm": water_gpm,
                "water_today_gal": _safe_int(wgal_st, 0),
                "water_leak": water_leak,
            },
            "shades": {
                "enabled": bool(sh_eid),
                "title": str(shades_cfg.get("title") or "Window Shades"),
                "pos": _safe_int(sh_at.get("current_position", 100 if sh_st == "open" else 0)),
                "closed_pos": _safe_int(shades_cfg.get("closed_position", 0)),
                "half_pos": _safe_int(shades_cfg.get("half_position", 55)),
                "open_pos": _safe_int(shades_cfg.get("open_position", 100)),
                "items": sh_items_out,
            },
            "media": {
                "enabled": bool(mp_eid),
                "on": mp_st not in ("off", "standby", "unavailable", "unknown", ""),
                "state": mp_st,
                "app": str(mp_at.get("app_name") or mp_at.get("media_title") or ""),
            },
            "pir_motion": pir_st == "on",
            "ambient": {
                "photos_enabled": len(self._photo_files) > 0,
                "photo_count": len(self._photo_files),
                "wash_active": wash_active,
                "wash_age_s": wash_age_s,
            },
            "voice": {
                "enabled": bool((self.cfg.get("voice") or {}).get("enabled", True)),
                "transcript": voice_copy["transcript"],
                "reply": voice_copy["reply"],
            },
            "motion_alert": alert_copy,
            "slider_pair": cur_pair,
            "slider_pairs": pairs_out,
            "scenes": scenes_out,
            "hero_left": {
                "enabled": bool(hl_cfg.get("entity_id")),
                "title": str(hl_cfg.get("title") or "TV Backlight"),
                "subtitle_off": str(hl_cfg.get("subtitle_off") or "OFF"),
                "on": hl_st == "on",
                "pct": _pct_from_bri(hl_at, hl_st),
                "presets": list(hl_cfg.get("presets") or [0, 25, 60, 85]),
            },
            "hero_right": {
                "enabled": bool(hr_cfg.get("entity_id")),
                "title": str(hr_cfg.get("title") or "Ambient Stage"),
                "subtitle": str(hr_cfg.get("subtitle_on") or "LIVE") if hr_st == "on" else str(hr_cfg.get("subtitle_off") or "OFF"),
                "on": hr_st == "on",
                "selected_option": hr_sel_st,
                "options": list(hr_cfg.get("select_options") or []),
            },
            "tiles": tiles_out,
            "house_tiles": house_tiles_out,
            "cameras": cams_out,
            "front_door": {
                "has_lock": bool(fl_eid),
                "locked": front_locked,
                "back_locked": back_locked,
                "door_open": door_open,
                "porch_on": porch_on,
            },
        }

    def _actuate_side_spec(self, sc: Dict[str, Any], pct: int) -> int:
        pct = max(0, min(100, int(pct)))
        eids = [str(e) for e in (sc.get("entity_ids") or []) if e]
        vs_eid = str(sc.get("virtual_slider_entity") or "")
        is_cover = bool(sc.get("is_cover", False)) or any(e.startswith("cover.") for e in eids)

        if is_cover:
            closed_pos = _safe_int(sc.get("closed_position", 0))
            hw_pos = closed_pos if pct <= 0 else min(100, int(round(closed_pos + (pct / 100.0) * (100 - closed_pos))))
            if eids:
                self._ha_service("cover", "set_cover_position", {"entity_id": eids, "position": hw_pos})
            return pct

        if pct <= 0:
            if eids:
                self._ha_service("light", "turn_off", {"entity_id": eids})
            if vs_eid:
                self._ha_service_async("light", "turn_off", {"entity_id": vs_eid})
            return 0

        k_min = _safe_int(sc.get("kelvin_min", 0))
        k_max = _safe_int(sc.get("kelvin_max", 0))
        kelvin = int(round(k_min + (pct / 100.0) * (k_max - k_min))) if (k_min and k_max) else 0
        for eid in eids:
            _, attrs, _ = self._ent(eid)
            modes = attrs.get("supported_color_modes") or []
            payload: Dict[str, Any] = {"entity_id": eid, "brightness_pct": pct}
            if kelvin > 0 and "color_temp" in modes:
                payload["color_temp_kelvin"] = kelvin
            self._ha_service("light", "turn_on", payload)
        if vs_eid:
            self._ha_service_async("light", "turn_on", {"entity_id": vs_eid, "brightness_pct": pct})
        return pct

    def execute_action(self, body: Dict[str, Any]) -> Dict[str, Any]:
        act = str(body.get("action") or "").strip()
        panel_id = str(body.get("panel") or "living")
        panels = self.cfg.get("panels") or {}
        pcfg = panels.get(panel_id) or next(iter(panels.values()), {})
        raw_pairs = self._configured_pairs_for_panel(pcfg)

        if act == "dismiss_motion":
            with self._lock:
                self._active_alert["active"] = False
                self._active_alert["expires_ts"] = 0.0
            return {"ok": True}

        if act == "sync_panel_av":
            with self._lock:
                self._panel_av[panel_id] = {
                    "brightness_pct": _safe_int(body.get("brightness_pct", 53), 53),
                    "volume_pct": _safe_int(body.get("volume_pct", 80), 80),
                    "volume_muted": bool(body.get("volume_muted", False)),
                }
            return {"ok": True}

        if act == "set_slider_pair":
            if not raw_pairs:
                return {"ok": True, "pair": 0}
            idx = int(body.get("pair", 0)) % len(raw_pairs)
            with self._lock:
                self._slider_pair[panel_id] = idx
            return {"ok": True, "pair": idx}

        if act in ("set_pair_side", "toggle_pair_side"):
            if not raw_pairs:
                return {"ok": False}
            side = "right" if str(body.get("side") or "").lower() == "right" else "left"
            pair_idx = int(body.get("pair", self._slider_pair.get(panel_id, 0))) % len(raw_pairs)
            sc = (raw_pairs[pair_idx] or {}).get(side) or {}
            if sc.get("is_system"):
                return {"ok": True}
            cur_state = self._serialize_slider_side(sc, self._panel_av.get(panel_id) or {})
            if act == "toggle_pair_side":
                target_pct = 0 if cur_state["on"] else (55 if cur_state["is_cover"] else 100)
            else:
                target_pct = max(0, min(100, _safe_int(body.get("pct", 0))))
            applied = self._actuate_side_spec(sc, target_pct)
            return {"ok": True, "pct": applied}

        if act == "run_scene":
            scene_id = str(body.get("scene_id") or "")
            sc_obj = next((s for s in (pcfg.get("scenes") or []) if str(s.get("id")) == scene_id), None)
            if not sc_obj:
                return {"ok": False}
            pct = max(0, min(100, _safe_int(sc_obj.get("pct", 100))))
            kelvin = _safe_int(sc_obj.get("kelvin", 0))
            target_eids = list(sc_obj.get("entity_ids") or [])
            if not target_eids and raw_pairs:
                p0 = raw_pairs[0]
                target_eids = list((p0.get("left") or {}).get("entity_ids") or []) + list((p0.get("right") or {}).get("entity_ids") or [])
            if pct <= 0:
                if target_eids:
                    self._ha_service("light", "turn_off", {"entity_id": target_eids})
                return {"ok": True}
            for eid in target_eids:
                _, attrs, _ = self._ent(str(eid))
                payload: Dict[str, Any] = {"entity_id": str(eid), "brightness_pct": pct}
                if kelvin > 0 and "color_temp" in (attrs.get("supported_color_modes") or []):
                    payload["color_temp_kelvin"] = kelvin
                self._ha_service("light", "turn_on", payload)
            return {"ok": True}

        if act == "set_hero_left":
            eid = str((pcfg.get("hero_left") or {}).get("entity_id") or "")
            pct = max(0, min(100, _safe_int(body.get("pct", 0))))
            if not eid:
                return {"ok": False}
            if pct <= 0:
                return {"ok": self._ha_service("light", "turn_off", {"entity_id": eid})}
            return {"ok": self._ha_service("light", "turn_on", {"entity_id": eid, "brightness_pct": pct})}

        if act == "toggle_hero_right":
            eid = str((pcfg.get("hero_right") or {}).get("entity_id") or "")
            if not eid:
                return {"ok": False}
            return {"ok": self._ha_service(eid.split(".", 1)[0], "toggle", {"entity_id": eid})}

        if act == "set_hero_right_option":
            sel_eid = str((pcfg.get("hero_right") or {}).get("select_entity") or "")
            opt = str(body.get("option") or "")
            if not sel_eid or not opt:
                return {"ok": False}
            return {"ok": self._ha_service(sel_eid.split(".", 1)[0], "select_option", {"entity_id": sel_eid, "option": opt})}

        if act == "media_off":
            for eid in pcfg.get("media_off_entities") or []:
                self._ha_service(str(eid).split(".", 1)[0], "turn_off", {"entity_id": str(eid)})
            return {"ok": True}

        if act == "toggle_media":
            eid = str(pcfg.get("media_player_entity") or "")
            if not eid:
                return {"ok": False}
            st, _, _ = self._ent(eid)
            svc = "turn_on" if st in ("off", "standby") else "media_play_pause"
            return {"ok": self._ha_service("media_player", svc, {"entity_id": eid})}

        if act == "toggle_entity":
            eid = str(body.get("entity_id") or "")
            if eid not in self._allowed_entities:
                return {"ok": False, "error": "Entity not in configured allowlist"}
            return {"ok": self._ha_service(eid.split(".", 1)[0], "toggle", {"entity_id": eid})}

        if act == "set_shade_position":
            shades_cfg = self.cfg.get("shades") or {}
            target_eid = str(body.get("entity_id") or shades_cfg.get("entity_id") or "")
            if not target_eid or target_eid not in self._allowed_entities:
                return {"ok": False}
            pos = max(0, min(100, _safe_int(body.get("position", 55))))
            return {"ok": self._ha_service("cover", "set_cover_position", {"entity_id": target_eid, "position": pos})}

        if act == "porch_boost":
            eids = [str(e) for e in (self.cfg.get("porch_boost_entities") or []) if e]
            if not eids:
                return {"ok": False}
            return {"ok": self._ha_service("light", "turn_on", {"entity_id": eids, "brightness_pct": 100})}

        if act in ("toggle_lock", "lock_all_doors", "lock_ev"):
            crown_cfg = self.cfg.get("crown") or {}
            if act == "lock_ev":
                ev_lk = str(crown_cfg.get("ev_lock_entity") or "")
                return {"ok": bool(ev_lk) and self._ha_service("lock", "lock", {"entity_id": ev_lk})}
            if act == "lock_all_doors":
                ok_any = False
                for k in ("front_lock_entity", "back_lock_entity"):
                    eid = str(crown_cfg.get(k) or "")
                    if eid:
                        ok_any = self._ha_service("lock", "lock", {"entity_id": eid}) or ok_any
                return {"ok": ok_any}
            which = str(body.get("which") or "front")
            lk_eid = str(crown_cfg.get("back_lock_entity" if which == "back" else "front_lock_entity") or self.cfg.get("lock_entity") or "")
            if not lk_eid:
                return {"ok": False}
            st, _, _ = self._ent(lk_eid)
            return {"ok": self._ha_service("lock", "unlock" if st == "locked" else "lock", {"entity_id": lk_eid})}

        if act == "all_off":
            for eid in self.cfg.get("all_off_entities") or []:
                self._ha_service(str(eid).split(".", 1)[0], "turn_off", {"entity_id": str(eid)})
            return {"ok": True}

        if act in ("set_climate_temp", "set_climate_mode"):
            t_id = str(body.get("thermostat_id") or "")
            t_cfgs = list(self.cfg.get("thermostats") or [])
            if not t_cfgs and self.cfg.get("climate_entity"):
                t_cfgs = [{"id": "main", "entity_id": self.cfg["climate_entity"], "min_temp": 64, "max_temp": 78}]
            tc = next((t for t in t_cfgs if str(t.get("id")) == t_id), t_cfgs[0] if t_cfgs else None)
            if not tc or not tc.get("entity_id"):
                return {"ok": False}
            cl_eid = str(tc["entity_id"])
            if act == "set_climate_mode":
                mode = str(body.get("mode") or "heat").lower()
                if mode not in ("heat", "cool", "heat_cool", "auto", "off"):
                    return {"ok": False}
                return {"ok": self._ha_service("climate", "set_hvac_mode", {"entity_id": cl_eid, "hvac_mode": mode})}
            lo = _safe_int(tc.get("min_temp", 62), 62)
            hi = _safe_int(tc.get("max_temp", 80), 80)
            temp = max(lo, min(hi, _safe_int(body.get("temperature", 70), 70)))
            return {"ok": self._ha_service("climate", "set_temperature", {"entity_id": cl_eid, "temperature": temp})}

        if act == "voice_text":
            text = str(body.get("text") or "").strip()
            if not text:
                return {"ok": False}
            voice_cfg = self.cfg.get("voice") or {}
            reply = "Command sent to Home Assistant Assist."
            try:
                payload_conv: Dict[str, Any] = {"text": text}
                if voice_cfg.get("agent_id"):
                    payload_conv["agent_id"] = str(voice_cfg["agent_id"])
                res = self._ha_request("/api/conversation/process", payload=payload_conv, timeout=12.0)
                speech = (((res or {}).get("response") or {}).get("speech") or {}).get("plain") or {}
                if speech.get("speech"):
                    reply = str(speech["speech"]).strip()
                if voice_cfg.get("tts_entity") and body.get("speak_out_loud", True):
                    self._ha_service_async("tts", "speak", {"entity_id": str(voice_cfg["tts_entity"]), "message": reply})
            except Exception as exc:
                reply = f"Assist error: {exc}"
            with self._lock:
                self._last_voice = {"transcript": text, "reply": reply}
            return {"ok": True, "transcript": text, "reply": reply}

        return {"ok": False, "error": f"Unknown action '{act}'"}

    def get_camera_jpeg(self, slug: str, fast: bool = False) -> bytes:
        cams = self.cfg.get("cameras") or {}
        spec = cams.get(slug) or next(iter(cams.values()), None)
        if not spec:
            raise RuntimeError("No cameras configured")
        now = time.time()
        ttl = 0.28 if (fast or self._active_alert.get("active")) else 1.4

        with self._cam_lock:
            cached = self._cam_cache.get(slug)
            if cached and (now - cached[0]) < ttl:
                return cached[1]

        raw = self._ha_request(f"/api/camera_proxy/{spec['entity_id']}", timeout=5.0)
        if not isinstance(raw, (bytes, bytearray)) or len(raw) < 128:
            if cached:
                return cached[1]
            raise RuntimeError(f"Empty snapshot from {spec['entity_id']}")

        im = Image.open(io.BytesIO(raw)).convert("RGB")
        crop_box = spec.get("crop")
        if crop_box and len(crop_box) == 4 and im.width >= crop_box[2] and im.height >= crop_box[3]:
            im = im.crop(tuple(crop_box))
        im.thumbnail((int(spec.get("max_w", 720)), int(spec.get("max_h", 965))), Image.Resampling.BILINEAR)
        out = io.BytesIO()
        im.save(out, format="JPEG", quality=int(spec.get("quality", 82)))
        jpg = out.getvalue()

        with self._cam_lock:
            self._cam_cache[slug] = (time.time(), jpg)
        return jpg

    def get_slideshow_jpeg(self, panel_id: str, slot: int, target_w: int = 720, target_h: int = 1280) -> bytes:
        if not self._photo_files:
            raise RuntimeError("No photos_dir configured")
        offset = int(hashlib.sha256(panel_id.encode("utf-8")).hexdigest()[:8], 16)
        idx = (max(0, slot) + offset) % len(self._photo_files)
        cache_key = f"{idx}_{target_w}x{target_h}"
        cached = self._photo_cache.get(cache_key)
        if cached:
            return cached

        im = ImageOps.exif_transpose(Image.open(self._photo_files[idx])).convert("RGB")
        # Upper-third face-safe portrait crop
        fitted = ImageOps.fit(im, (target_w, target_h), method=Image.Resampling.LANCZOS, centering=(0.5, 0.24))
        out = io.BytesIO()
        fitted.save(out, format="JPEG", quality=84)
        jpg = out.getvalue()
        if len(self._photo_cache) > 48:
            self._photo_cache.clear()
        self._photo_cache[cache_key] = jpg
        return jpg


def main() -> None:
    ap = argparse.ArgumentParser(description="Unified Wall OS LAN Hub (Rooted Brilliant + SONOFF NSPanel Pro)")
    ap.add_argument("--config", default="config/hub_config.json", help="Path to hub_config.json")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8790)
    args = ap.parse_args()

    hub = NSPanelHub(Path(args.config))

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *a: object) -> None:
            return

        def _send_json(self, code: int, obj: Dict[str, Any]) -> None:
            data = json.dumps(obj).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_OPTIONS(self) -> None:
            self.send_response(204)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")
            self.end_headers()

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            qs = urllib.parse.parse_qs(parsed.query)

            if parsed.path in ("/", "/v1/panel/ui"):
                if not WEB_UI_HTML_PATH.exists():
                    self._send_json(404, {"ok": False, "error": "nspro/panel_web_v2.html not found"})
                    return
                html = WEB_UI_HTML_PATH.read_bytes()
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(html)))
                self.end_headers()
                self.wfile.write(html)
                return

            if parsed.path == "/v1/panel/state":
                pid = (qs.get("panel") or ["living"])[0]
                self._send_json(200, hub.get_panel_state(pid))
                return

            if parsed.path == "/v1/panel/photo.jpg":
                pid = (qs.get("panel") or ["living"])[0]
                slot = _safe_int((qs.get("slot") or ["0"])[0], 0)
                w = max(240, min(1440, _safe_int((qs.get("w") or ["720"])[0], 720)))
                h = max(240, min(1920, _safe_int((qs.get("h") or ["1280"])[0], 1280)))
                try:
                    jpg = hub.get_slideshow_jpeg(pid, slot, w, h)
                    self.send_response(200)
                    self.send_header("Content-Type", "image/jpeg")
                    self.send_header("Cache-Control", "public, max-age=300")
                    self.send_header("Content-Length", str(len(jpg)))
                    self.end_headers()
                    self.wfile.write(jpg)
                except Exception as exc:
                    self._send_json(404, {"ok": False, "error": str(exc)})
                return

            if parsed.path.startswith("/v1/panel/cam/"):
                name = parsed.path.rsplit("/", 1)[-1]
                slug = name[:-4] if name.lower().endswith(".jpg") else name
                fast = (qs.get("fast") or ["0"])[0] == "1"
                try:
                    jpg = hub.get_camera_jpeg(slug, fast=fast)
                    self.send_response(200)
                    self.send_header("Content-Type", "image/jpeg")
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Content-Length", str(len(jpg)))
                    self.end_headers()
                    self.wfile.write(jpg)
                except Exception as exc:
                    self._send_json(502, {"ok": False, "error": str(exc)})
                return

            self._send_json(404, {"ok": False})

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length") or "0")
            raw = self.rfile.read(length) if length > 0 else b"{}"
            body = json.loads(raw.decode("utf-8", errors="replace")) if raw else {}
            if self.path.startswith("/v1/panel/action"):
                self._send_json(200, hub.execute_action(body))
                return
            if self.path.startswith("/v1/panel/test_motion"):
                self._send_json(
                    200,
                    hub.trigger_test_motion(
                        cam=str(body.get("cam") or ""),
                        label=str(body.get("label") or ""),
                        seconds=float(body.get("seconds") or 25.0),
                    ),
                )
                return
            self._send_json(404, {"ok": False})

    print(f"[unified-wall-hub] Listening on http://{args.host}:{args.port} (Web UI: /v1/panel/ui?panel=nspro)", flush=True)
    ThreadingHTTPServer((args.host, args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
