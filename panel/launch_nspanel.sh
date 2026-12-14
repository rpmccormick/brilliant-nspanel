#!/bin/sh
set -e

if [ -f /etc/brilliant-nspanel.env ]; then
    set -a
    . /etc/brilliant-nspanel.env
    set +a
fi

export LANG=C.UTF-8
export QT_QPA_PLATFORM=eglfs
export QT_QPA_EGLFS_HIDECURSOR=1
export QT_QPA_EGLFS_WIDTH=720
export QT_QPA_EGLFS_HEIGHT=1280
export QML_DISABLE_DISK_CACHE=1
export XDG_RUNTIME_DIR=/tmp/nspanel-runtime
mkdir -p "$XDG_RUNTIME_DIR" /opt/brilliant-nspanel/state
chmod 700 "$XDG_RUNTIME_DIR"

umount -l /sys/class/graphics/fb0/blank 2>/dev/null || true
umount -l /sys/class/backlight/backlight_lcd/brightness 2>/dev/null || true

echo 0 > /sys/class/graphics/fb0/blank 2>/dev/null || true
echo 0 > /sys/class/backlight/backlight_lcd/bl_power 2>/dev/null || true
echo "${NSPANEL_DAY_BRIGHTNESS:-8}" > /sys/class/backlight/backlight_lcd/brightness 2>/dev/null || true

/usr/bin/python3.10 /opt/brilliant-nspanel/brilliant_ns_hw.py &
HW_PID=$!
trap "kill $HW_PID 2>/dev/null || true" EXIT INT TERM

sleep 0.4
exec /usr/bin/qmlscene -platform eglfs /opt/brilliant-nspanel/brilliant_nspanel.qml
