# SONOFF NSPanel Pro (`480×480` Android) Companion Shell

Runs the exact same dark **Unified Wall OS V2** interface as rooted Brilliant (1G–4G) panels on an ADB-enabled **SONOFF NSPanel Pro / NSPanel Pro 120** (`480×480` Rockchip PX30 Android 8.1), driven by the same `hub/nspanel_hub.py` configuration (`panels.nspro` in `config/hub_config.json`) with **zero Home Assistant credentials stored on the wall panel**.

## Features
- **Identical Multi-Hardware V2 Layout:** Top Weather + Unified Status Crown Pill (`[ ✓ / FRONT / WATER | 🏠 | EV % / LOCKED ]`), `<` / `>` 5-pair dual vertical capsule sliders, quick scene strip, Push-to-Talk Home Assistant Assist bar, and 5-slot bottom dock (`MEDIA | LIGHTS | 70° Circular Thermostat | SYSTEM | CAMS`).
- **Immersive Fullscreen Auto-Boot APK (`io.unifiedwall.nspanel`):** Zero-Gradle CLI build (`./nspro/apk/build.sh`) installs cleanly alongside stock apps, hides system bars (`SYSTEM_UI_FLAG_IMMERSIVE_STICKY`), auto-launches on `BOOT_COMPLETED`, and dims the hardware window to `20%` during the optional ambient photo screensaver.
- **True `0%` LCD Sleep Fix:** Disabling Android's stock Dream flip-clock screensaver allows the NSPanel Pro LCD backlight to power completely down to `actual_brightness = 0` when idle while waking on a single tap.

## Quick Start (ADB)

```bash
# 1. Build the lightweight fullscreen WebView APK (~25 KB, zero Gradle needed):
chmod +x nspro/apk/build.sh
./nspro/apk/build.sh

# 2. Connect via ADB to your SONOFF NSPanel Pro and install:
adb connect 192.168.1.60:5555
adb install -r nspro/apk/build/UnifiedWallPanel_v0.2.0.apk

# 3. Disable stock always-on Dream screensaver for true 0% backlight sleep & silence touch clicks:
adb shell settings put secure screensaver_enabled 0
adb shell settings put system sound_effects_enabled 0

# 4. Point the app at your LAN nspanel_hub.py instance (saved in SharedPreferences for reboots):
adb shell am start -a android.intent.action.VIEW \
  -n io.unifiedwall.nspanel/.MainActivity \
  -d "http://192.168.1.50:8790/v1/panel/ui?panel=nspro"
```
