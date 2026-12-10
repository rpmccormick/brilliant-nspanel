#!/usr/bin/env python3
"""Config-Driven LAN State, Action & 720p Camera Proxy Hub for Brilliant NSPanel Decks.

Why run a tiny LAN hub instead of putting Home Assistant tokens on the wall switch?
1. Zero credentials (`HA_TOKEN`) are ever stored on the in-wall IoT panel.
2. 4K/2K RTSP/Protect camera snapshots (1–2 MB JPEGs) are downscaled to crisp 720px frames
   (~45–120 KB) in <5 ms on your HA/Docker host, saving ~95% Wi-Fi/CPU decode load on the
   panel's dual-core 32-bit ARMv7 i.MX6 processor.
3. Evaluates configured motion/person/vehicle/doorbell triggers every ~0.65s and triggers
   automatic max-brightness 3 FPS fullscreen camera pop-ups on entryway panels.

Usage:
    export HA_TOKEN="eyJ..."
    python3 hub/nspanel_hub.py --config config/hub_config.json --port 8790
"""
from __future__ import annotations

import argparse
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

from PIL import Image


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


class NSPanelHub:
    def __init__(self, config_path: Path) -> None:
        self.cfg: Dict[str, Any] = json.loads(config_path.read_text(encoding="utf-8"))
        self.ha_url = str(os.environ.get("HA_URL") or self.cfg.get("ha_url") or "http://homeassistant.local:8123").rstrip("/")
        self.ha_token = os.environ.get("HA_TOKEN", "").strip().strip("\"'")
        self.poll_interval_s = max(0.3, float(self.cfg.get("poll_interval_s", 0.65)))

        self._lock = threading.Lock()
        self._states: Dict[str, Dict[str, Any]] = {}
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

        self._cam_lock = threading.Lock()
        self._cam_cache: Dict[str, Tuple[float, bytes]] = {}
        self._allowed_entities = self._collect_allowed_entities()

        threading.Thread(target=self._poll_loop, name="NSPanel-HA-Poller", daemon=True).start()

    def _collect_allowed_entities(self) -> set[str]:
        allowed: set[str] = set()
        for key in ("porch_boost_entities", "all_off_entities"):
            for eid in self.cfg.get(key) or []:
                allowed.add(str(eid))
        for t in self.cfg.get("house_tiles") or []:
            if t.get("entity_id"):
                allowed.add(str(t["entity_id"]))
        for pcfg in (self.cfg.get("panels") or {}).values():
            for hkey in ("hero_left", "hero_right"):
                h = pcfg.get(hkey) or {}
                if h.get("entity_id"):
                    allowed.add(str(h["entity_id"]))
                if h.get("select_entity"):
                    allowed.add(str(h["select_entity"]))
            for sl in pcfg.get("sliders") or []:
                for eid in sl.get("entity_ids") or []:
                    allowed.add(str(eid))
                if sl.get("virtual_slider_entity"):
                    allowed.add(str(sl["virtual_slider_entity"]))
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

    def _ent(self, eid: str) -> Tuple[str, Dict[str, Any]]:
        if not eid:
            return "off", {}
        row = self._states.get(eid) or {}
        return str(row.get("state") or "off"), dict(row.get("attributes") or {})

    def _serialize_tile(self, t: Dict[str, Any]) -> Dict[str, Any]:
        eid = str(t.get("entity_id") or "")
        st, at = self._ent(eid)
        is_on = st == "on"
        return {
            "title": str(t.get("title") or eid),
            "entity_id": eid,
            "on": is_on,
            "pct": _pct_from_bri(at, st),
            "accent": str(t.get("accent") or "#F59E0B"),
            "icon": str(t.get("icon") or "bulb"),
        }

    def get_panel_state(self, panel_id: str) -> Dict[str, Any]:
        panels = self.cfg.get("panels") or {}
        pcfg = panels.get(panel_id) or next(iter(panels.values()), {})
        now = time.time()

        with self._lock:
            wx_st, wx_at = self._ent(str(self.cfg.get("weather_entity") or ""))
            cl_st, cl_at = self._ent(str(self.cfg.get("climate_entity") or ""))
            lk_st, _ = self._ent(str(self.cfg.get("lock_entity") or ""))
            dc_st, _ = self._ent(str(self.cfg.get("door_contact_entity") or ""))
            pir_st, _ = self._ent(str(pcfg.get("pir_motion_entity") or ""))

            porch_ents = self.cfg.get("porch_boost_entities") or []
            porch_on = any(self._ent(str(e))[0] == "on" for e in porch_ents)

            hl_cfg = pcfg.get("hero_left") or {}
            hl_st, hl_at = self._ent(str(hl_cfg.get("entity_id") or ""))

            hr_cfg = pcfg.get("hero_right") or {}
            hr_st, _ = self._ent(str(hr_cfg.get("entity_id") or ""))
            hr_sel_st, _ = self._ent(str(hr_cfg.get("select_entity") or ""))

            sliders_out = []
            for sl in pcfg.get("sliders") or []:
                pcts = []
                for eid in sl.get("entity_ids") or []:
                    s_st, s_at = self._ent(str(eid))
                    if s_st == "on":
                        pcts.append(_pct_from_bri(s_at, s_st))
                sliders_out.append(
                    {
                        "id": str(sl.get("id") or "slider"),
                        "title": str(sl.get("title") or "Lights"),
                        "hint": str(sl.get("hint") or ""),
                        "accent": str(sl.get("accent") or "#F59E0B"),
                        "pct": max(pcts) if pcts else 0,
                    }
                )

            tiles_out = [self._serialize_tile(t) for t in (pcfg.get("tiles") or [])]
            house_tiles_out = [self._serialize_tile(t) for t in (self.cfg.get("house_tiles") or [])]
            alert_copy = dict(self._active_alert)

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

        return {
            "ok": True,
            "panel": panel_id,
            "badge": str(pcfg.get("badge") or panel_id.upper()),
            "layout": str(pcfg.get("layout") or "living"),
            "auto_motion_popup": bool(pcfg.get("auto_motion_popup", False)),
            "default_camera": str(pcfg.get("default_camera") or (cams_out[0]["slug"] if cams_out else "")),
            "clock_time": time.strftime("%I:%M %p").lstrip("0"),
            "clock_date": time.strftime("%a, %b %d").upper().replace(" 0", " "),
            "weather": {
                "temp": wx_at.get("temperature", "--"),
                "condition": wx_st.replace("_", " ").replace("-", " ").title(),
            },
            "climate": {
                "enabled": bool(self.cfg.get("climate_entity")),
                "current": cl_at.get("current_temperature", 70),
                "target": cl_at.get("temperature", 70),
                "action": cl_at.get("hvac_action", cl_st or "idle"),
                "min_temp": int(self.cfg.get("climate_min_temp", 64)),
                "max_temp": int(self.cfg.get("climate_max_temp", 76)),
            },
            "pir_motion": pir_st == "on",
            "motion_alert": alert_copy,
            "hero_left": {
                "title": str(hl_cfg.get("title") or "TV Backlight"),
                "subtitle_off": str(hl_cfg.get("subtitle_off") or "OFF"),
                "on": hl_st == "on",
                "pct": _pct_from_bri(hl_at, hl_st),
                "presets": list(hl_cfg.get("presets") or [0, 25, 60, 85]),
            },
            "hero_right": {
                "title": str(hr_cfg.get("title") or "Ambient Stage"),
                "subtitle": str(hr_cfg.get("subtitle_on") or "LIVE") if hr_st == "on" else str(hr_cfg.get("subtitle_off") or "OFF"),
                "on": hr_st == "on",
                "selected_option": hr_sel_st,
                "options": list(hr_cfg.get("select_options") or []),
            },
            "sliders": sliders_out,
            "tiles": tiles_out,
            "house_tiles": house_tiles_out,
            "cameras": cams_out,
            "front_door": {
                "has_lock": bool(self.cfg.get("lock_entity")),
                "locked": lk_st == "locked",
                "door_open": dc_st == "on",
                "porch_on": porch_on,
            },
        }

    def execute_action(self, body: Dict[str, Any]) -> Dict[str, Any]:
        act = str(body.get("action") or "").strip()
        panel_id = str(body.get("panel") or "")
        pcfg = (self.cfg.get("panels") or {}).get(panel_id) or next(iter((self.cfg.get("panels") or {}).values()), {})

        if act == "dismiss_motion":
            with self._lock:
                self._active_alert["active"] = False
                self._active_alert["expires_ts"] = 0.0
            return {"ok": True}

        if act == "set_hero_left":
            eid = str((pcfg.get("hero_left") or {}).get("entity_id") or "")
            pct = max(0, min(100, int(body.get("pct", 0))))
            if not eid:
                return {"ok": False}
            if pct <= 0:
                return {"ok": self._ha_service("light", "turn_off", {"entity_id": eid})}
            return {"ok": self._ha_service("light", "turn_on", {"entity_id": eid, "brightness_pct": pct})}

        if act == "toggle_hero_right":
            eid = str((pcfg.get("hero_right") or {}).get("entity_id") or "")
            if not eid:
                return {"ok": False}
            dom = eid.split(".", 1)[0]
            return {"ok": self._ha_service(dom, "toggle", {"entity_id": eid})}

        if act == "set_hero_right_option":
            sel_eid = str((pcfg.get("hero_right") or {}).get("select_entity") or "")
            opt = str(body.get("option") or "")
            if not sel_eid or not opt:
                return {"ok": False}
            dom = sel_eid.split(".", 1)[0]
            return {"ok": self._ha_service(dom, "select_option", {"entity_id": sel_eid, "option": opt})}

        if act == "set_slider":
            sid = str(body.get("slider_id") or "")
            pct = max(0, min(100, int(body.get("pct", 0))))
            sl = next((s for s in (pcfg.get("sliders") or []) if s.get("id") == sid), None)
            if not sl:
                return {"ok": False, "error": "Unknown slider"}
            eids = [str(e) for e in (sl.get("entity_ids") or [])]
            vs_eid = str(sl.get("virtual_slider_entity") or "")
            if pct <= 0:
                targets = eids + ([vs_eid] if vs_eid else [])
                return {"ok": self._ha_service("light", "turn_off", {"entity_id": targets})}
            k_min = int(sl.get("kelvin_min", 0))
            k_max = int(sl.get("kelvin_max", 0))
            kelvin = int(round(k_min + (pct / 100.0) * (k_max - k_min))) if (k_min and k_max) else 0
            for eid in eids:
                _, attrs = self._ent(eid)
                modes = attrs.get("supported_color_modes") or []
                payload: Dict[str, Any] = {"entity_id": eid, "brightness_pct": pct}
                if kelvin > 0 and "color_temp" in modes:
                    payload["color_temp_kelvin"] = kelvin
                self._ha_service("light", "turn_on", payload)
            if vs_eid:
                self._ha_service("light", "turn_on", {"entity_id": vs_eid, "brightness_pct": pct})
            return {"ok": True, "pct": pct}

        if act in ("reading_bright", "warm_relax"):
            pct = 100 if act == "reading_bright" else 55
            kelvin = 4000 if act == "reading_bright" else 2700
            for sl in (pcfg.get("sliders") or [])[:1]:
                for eid in sl.get("entity_ids") or []:
                    _, attrs = self._ent(str(eid))
                    payload = {"entity_id": str(eid), "brightness_pct": pct}
                    if "color_temp" in (attrs.get("supported_color_modes") or []):
                        payload["color_temp_kelvin"] = kelvin
                    self._ha_service("light", "turn_on", payload)
                if sl.get("virtual_slider_entity"):
                    self._ha_service("light", "turn_on", {"entity_id": str(sl["virtual_slider_entity"]), "brightness_pct": pct})
            return {"ok": True}

        if act == "media_off":
            for eid in pcfg.get("media_off_entities") or []:
                dom = str(eid).split(".", 1)[0]
                self._ha_service(dom, "turn_off", {"entity_id": str(eid)})
            return {"ok": True}

        if act == "toggle_entity":
            eid = str(body.get("entity_id") or "")
            if eid not in self._allowed_entities:
                return {"ok": False, "error": "Entity not in configured allowlist"}
            dom = eid.split(".", 1)[0]
            return {"ok": self._ha_service(dom, "toggle", {"entity_id": eid})}

        if act == "porch_boost":
            eids = [str(e) for e in (self.cfg.get("porch_boost_entities") or [])]
            if not eids:
                return {"ok": False}
            return {"ok": self._ha_service("light", "turn_on", {"entity_id": eids, "brightness_pct": 100})}

        if act == "toggle_lock":
            lk_eid = str(self.cfg.get("lock_entity") or "")
            if not lk_eid:
                return {"ok": False}
            st, _ = self._ent(lk_eid)
            return {"ok": self._ha_service("lock", "unlock" if st == "locked" else "lock", {"entity_id": lk_eid})}

        if act == "all_off":
            for eid in self.cfg.get("all_off_entities") or []:
                dom = str(eid).split(".", 1)[0]
                self._ha_service(dom, "turn_off", {"entity_id": str(eid)})
            return {"ok": True}

        if act == "set_climate_temp":
            cl_eid = str(self.cfg.get("climate_entity") or "")
            if not cl_eid:
                return {"ok": False}
            lo = int(self.cfg.get("climate_min_temp", 64))
            hi = int(self.cfg.get("climate_max_temp", 76))
            temp = max(lo, min(hi, int(body.get("temperature", 70))))
            return {"ok": self._ha_service("climate", "set_temperature", {"entity_id": cl_eid, "temperature": temp})}

        return {"ok": False, "error": f"Unknown action '{act}'"}

    def get_camera_jpeg(self, slug: str, fast: bool = False) -> bytes:
        cams = self.cfg.get("cameras") or {}
        spec = cams.get(slug) or next(iter(cams.values()), None)
        if not spec:
            raise RuntimeError("No cameras configured")
        now = time.time()
        ttl = 0.32 if (fast or self._active_alert.get("active")) else 1.4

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


def main() -> None:
    ap = argparse.ArgumentParser(description="Brilliant NSPanel LAN Proxy & Camera Downscaler")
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

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            qs = urllib.parse.parse_qs(parsed.query)
            if parsed.path == "/v1/panel/state":
                pid = (qs.get("panel") or ["living"])[0]
                self._send_json(200, hub.get_panel_state(pid))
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

    print(f"[brilliant-nspanel-hub] Listening on http://{args.host}:{args.port}", flush=True)
    ThreadingHTTPServer((args.host, args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
