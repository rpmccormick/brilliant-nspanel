# brilliant-nspanel — Unified Wall OS (`v0.2.0`)

Unified **Home Assistant Wall OS** for **Rooted Brilliant Smart Home Control panels (1-Gang through 4-Gang)** (`720×1280` NXP i.MX6 Linux) and **SONOFF NSPanel Pro** (`480×480` Android) — combining **native 54fps OpenGL ES 2.0 (`QtQuick 2.15` / `EglFS`, `-54 MB` net RAM vs stock Brilliant UI)**, **zero-lag 5-pair physical capacitive slider remapping (`/dev/input/event1` on `seat1`)**, **zero-blink VFS kernel-FD `mipi_dsi_disable` guard**, **`3.5 FPS` motion-triggered camera pop-ups**, **zero `HA_TOKEN` on in-wall switches**, and **2-second rollback to stock Brilliant UI**.

<p align="center">
  <img src="docs/unified_wall_os_demo.gif" alt="Unified Wall OS on SONOFF NSPanel Pro and Rooted Brilliant 2-Gang" width="360" />
  &nbsp;&nbsp;
  <img src="docs/brilliant_sliders_demo.gif" alt="Zero-Lag Physical Capacitive Sliders and 5-Pair Hardware PWM Brightness Remap" width="360" />
</p>

---

## Key Architectural Highlights

### 1. Native 54fps OpenGL ES 2.0 & Strictly Negative Net Memory (`-54 MB` RSS)
Brilliant panels decouple physical gangbox hardware (`message_bus.service`) from the touchscreen UI (`switch_ui_app.service`, a standalone Qt 5.15.7 `EglFS` binary on `/dev/fb0` `720×1280` @ `54 Hz`):
- Stock `/data/switch-ui/switch-ui` consumes **`~124 MB` RSS** (`~3.5%` idle CPU).
- Native `/usr/bin/qmlscene -platform eglfs` (pre-installed on stock Brilliant firmware alongside `QtQuick 2.15` and Vivante `galcore` OpenGL ES 2.0) + `panel/brilliant_ns_hw.py` (stdlib-only Python 3.10) consumes **`~70 MB` RSS total** — **freeing `+54 MB` RAM** on the 1 GB panel with `<16 ms` touch latency and zero Chromium/WebEngine overhead.
- **`message_bus.service` stays 100% untouched:** Wired gangbox relays/dimmers, BLE mesh lights, PIR motion sensors, and [`joyfulhouse/brilliant-mqtt`](https://github.com/joyfulhouse/brilliant-mqtt) keep running locally alongside `brilliant-nspanel`.

### 2. Zero-Blink VFS Kernel-FD `mipi_dsi_disable` Guard (`panel/brilliant_ns_hw.py`)
When `switch_ui_app.service` is stopped, stock `hardware.ini` attempts to write `1` to `/sys/class/graphics/fb0/blank` (`mipi_dsi_disable`) and `0` to `/sys/class/backlight/backlight_lcd/brightness` every `~10.5s`, powering down the `RT050TC14I-F19` MIPI-DSI rail and sleeping the Goodix `/dev/input/event0` touch controller.
- `brilliant_ns_hw.py` opens persistent `O_RDWR` kernel file descriptors to `fb0/blank` and `backlight_lcd/brightness` **before** bind-mounting `/tmp/nspanel_*_guard` sink files over sysfs (plus a `/dev/kmsg` safety watcher).
- Result: **Zero 10.5-second blinks**, instant `0..15` hardware PWM dimming (day / evening / night tiers + true `0%` backlight sleep while Goodix I2C touch stays live 24/7 for single-tap wake), and **zero modifications to `/data/switch-ui`**.

### 3. Zero-Lag 5-Pair Physical Capacitive Slider Remapper (`/dev/input/event1` on `seat1`)
Stock `/etc/udev/rules.d/99-captouch-seat.rules` already isolates the physical `MSP430FR2633` capacitive slider troughs (`brilliant_captouch`, `/dev/input/event1`) onto **`ID_SEAT="seat1"`**, so Qt `EglFS` (`libinput` on `seat0`) binds only the LCD touchscreen with zero slider crosstalk:
- `CapTouchSliderDriver` opens `/dev/input/event1` non-exclusively (`O_RDONLY | O_NONBLOCK`, never `EVIOCGRAB`) and seeds `ABS_MT_SLOT` via `EVIOCGABS` so 1D vertical strip `ABS_MT_POSITION_X=0` frames never misroute touches.
- Mirrors finger motion at **24 Hz** onto the dual vertical capsule sliders (`127.0.0.1:8765/sliders`) while coalescing Home Assistant updates.
- Tapping **`‹` / `›`** dynamically remaps the physical troughs across **5 configured pairs**:
  - **Pairs `0..3`:** Room light groups (with optional `kelvin_min..kelvin_max` warm-to-daylight curve) and motorized window shades (`cover.set_cover_position` with optional sill floor). Supports **slide**, **single-tap toggle**, and **double-tap 100%**.
  - **Pair `4` (`SCREEN BRIGHT | PANEL VOLUME`):** Handled locally on-panel in **`<1 ms`** — Left slider drives hardware LCD PWM brightness (`1..15`, single-tap resets daytime default); Right slider drives ALSA `Speaker-Gain` (`0..255` + `PCM` true mute with `20%..80%` unmute clamp and soft 659/880 Hz confirmation chime).
- Tapping **`🏠`** in the Top Status Crown (or letting the panel go idle/off) automatically resets back to **`Home` + `Pair 0`**.

### 4. Unified Multi-Hardware V2 HMI (Rooted Brilliant + SONOFF NSPanel Pro)
One `config/hub_config.json` drives both hardware families from `hub/nspanel_hub.py` (`:8790`):
- **Rooted Brilliant (1G–4G):** Native `QtQuick 2.15` (`panel/brilliant_nspanel.qml`) with role-specific Home decks (`layout: "living"` 5-pair slider deck or `layout: "entry"` live multi-camera security deck) + shared 5-slot V2 bottom dock (**`MEDIA | LIGHTS | 70° Circular Thermostat | SYSTEM | CAMS`**).
- **SONOFF NSPanel Pro (`480×480` Android):** Matching responsive V2 web shell (`GET /v1/panel/ui?panel=nspro`, `nspro/panel_web_v2.html`) + zero-Gradle immersive fullscreen auto-boot Android launcher APK (`nspro/apk/`).
- **Zero `HA_TOKEN` on Wall Hardware + `<5 ms` RAM Camera Downscaling:** Long-lived Home Assistant tokens never leave your LAN hub host. 4K/2K RTSP/Protect camera snapshots (`1–2 MB`) are resized in RAM to `720px` JPEGs (`~45–120 KB`) for flicker-free double-buffered **`3.5 FPS` fullscreen doorbell/motion camera takeovers**, plus an optional **`~20%` dimmed ambient photo screensaver** (`photos_dir`) with alternating Top ⇄ Bottom anti-burn-in weather/clock HUD and touch-only exit.

![UI Architecture Preview](docs/preview.svg)

---

## Quick Start

### 1. Start the LAN Hub (on any Linux / Docker / Home Assistant host)

```bash
pip install -r hub/requirements.txt
cp config/hub_config.example.json config/hub_config.json
# Edit config/hub_config.json with your Home Assistant entity IDs

export HA_URL="http://homeassistant.local:8123"
export HA_TOKEN="YOUR_LONG_LIVED_HA_ACCESS_TOKEN"
python3 hub/nspanel_hub.py --config config/hub_config.json --port 8790
```

### 2. Deploy to Rooted Brilliant Panels (1G–4G via SSH)

Works out-of-the-box alongside [`joyfulhouse/brilliant-mqtt`](https://github.com/joyfulhouse/brilliant-mqtt):

```bash
chmod +x scripts/nspanel-ctl.sh

# Deploy Living Room 5-pair slider layout:
./scripts/nspanel-ctl.sh install 192.168.1.62 living http://192.168.1.50:8790

# Deploy Front Entryway camera/security layout (with 3.5 FPS auto-motion camera takeover):
./scripts/nspanel-ctl.sh install 192.168.1.63 entry http://192.168.1.50:8790
```

### 3. Deploy to SONOFF NSPanel Pro (`480×480` Android via ADB)

See [`nspro/README.md`](nspro/README.md) for full details, or run:

```bash
chmod +x nspro/apk/build.sh
./nspro/apk/build.sh

adb connect 192.168.1.60:5555
adb install -r nspro/apk/build/UnifiedWallPanel_v0.2.0.apk
adb shell settings put secure screensaver_enabled 0
adb shell am start -a android.intent.action.VIEW \
  -n io.unifiedwall.nspanel/.MainActivity \
  -d "http://192.168.1.50:8790/v1/panel/ui?panel=nspro"
```

### 4. Test Motion Takeover, Capture `/dev/fb0` Screenshots, or Restore Stock UI

```bash
# Grab an exact 720x1280 PNG from the active EglFS framebuffer page:
./scripts/nspanel-ctl.sh screenshot 192.168.1.63 entry_screen.png

# Test automatic 3.5 FPS motion camera takeover without walking outside:
curl -X POST http://192.168.1.50:8790/v1/panel/test_motion \
  -H "Content-Type: application/json" \
  -d '{"cam":"doorbell","label":"PERSON AT FRONT DOOR","seconds":20}'

# Revert to stock Brilliant UI in ~2 seconds anytime (or tap "Restore Stock Brilliant UI" 2x on panel):
./scripts/nspanel-ctl.sh restore-stock 192.168.1.63
```

---

## License & Ecosystem Compatibility

Released under the **MIT License**. Built to run cleanly alongside [`joyfulhouse/brilliant-mqtt`](https://github.com/joyfulhouse/brilliant-mqtt) without touching `message_bus.service` or `/data/switch-ui`. Maintainers and contributors of `brilliant-mqtt`, `brilliant-ha-kiosk`, or NSPanel Pro projects are welcome to copy, adapt, or fold the `seat1` `evdev` slider driver, VFS kernel-FD `mipi_dsi_disable` blanking guard, or `EglFS` QML components directly into upstream tools.

* Companion open-source Home Assistant & embedded hardware projects (`brilliant-mqtt`, `RPMLight`, `TPUaaS`, `WROOF`): [https://svsrva.com/portfolio](https://svsrva.com/portfolio)
