#!/usr/bin/env bash
# Turnkey SSH installer, status checker, framebuffer screenshotter & stock-UI rollback
# for Rooted Brilliant Smart Home Control panels (1-Gang, 2-Gang, 3-Gang, 4-Gang).
set -euo pipefail

CMD="${1:-help}"
PANEL_IP="${2:-}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
    cat <<EOF
Usage:
  ./scripts/nspanel-ctl.sh install <panel-ip> <panel-id> <hub-url>
  ./scripts/nspanel-ctl.sh restore-stock <panel-ip>
  ./scripts/nspanel-ctl.sh status <panel-ip>
  ./scripts/nspanel-ctl.sh screenshot <panel-ip> [output.png]

Examples:
  ./scripts/nspanel-ctl.sh install 192.168.1.62 living http://192.168.1.50:8790
  ./scripts/nspanel-ctl.sh install 192.168.1.63 entry  http://192.168.1.50:8790
  ./scripts/nspanel-ctl.sh restore-stock 192.168.1.62
EOF
}

if [[ "$CMD" == "help" || -z "$PANEL_IP" ]]; then
    usage
    exit 0
fi

case "$CMD" in
    install)
        PANEL_ID="${3:-living}"
        HUB_URL="${4:-http://192.168.1.50:8790}"
        echo "[1/3] Uploading Unified Wall OS V2 QML & hardware daemon to root@${PANEL_IP}..."
        ssh "root@${PANEL_IP}" "mkdir -p /opt/brilliant-nspanel/state"
        scp "${REPO_DIR}/panel/brilliant_ns_hw.py" \
            "${REPO_DIR}/panel/brilliant_nspanel.qml" \
            "${REPO_DIR}/panel/launch_nspanel.sh" \
            "root@${PANEL_IP}:/opt/brilliant-nspanel/"
        scp "${REPO_DIR}/panel/brilliant-nspanel.service" \
            "root@${PANEL_IP}:/etc/systemd/system/brilliant-nspanel.service"

        echo "[2/3] Writing /etc/brilliant-nspanel.env & validating QML syntax..."
        ssh "root@${PANEL_IP}" "cat > /etc/brilliant-nspanel.env <<ENV
NSPANEL_ID=${PANEL_ID}
NSPANEL_HUB_URL=${HUB_URL}
NSPANEL_TZ=EST5EDT,M3.2.0,M11.1.0
NSPANEL_DAY_BRIGHTNESS=8
NSPANEL_SLIDER_DISPATCH=1
NSPANEL_SLIDER_SWAP_SIDES=auto
NSPANEL_SLIDER_INVERT_Y=0
ENV
chmod 600 /etc/brilliant-nspanel.env
chmod +x /opt/brilliant-nspanel/brilliant_ns_hw.py /opt/brilliant-nspanel/launch_nspanel.sh
/usr/bin/qmllint /opt/brilliant-nspanel/brilliant_nspanel.qml"

        echo "[3/3] Handing off display from switch_ui_app.service -> brilliant-nspanel.service..."
        ssh "root@${PANEL_IP}" "systemctl daemon-reload && \
            systemctl disable --now switch_ui_app.service && \
            systemctl enable --now brilliant-nspanel.service && \
            sleep 3 && \
            systemctl is-active brilliant-nspanel.service message_bus.service"
        echo "Done! Unified Wall OS V2 is live on ${PANEL_IP} (role=${PANEL_ID})."
        ;;

    restore-stock)
        echo "Restoring stock Brilliant switch_ui_app.service on root@${PANEL_IP}..."
        ssh "root@${PANEL_IP}" "systemctl disable --now brilliant-nspanel.service || true; \
            umount -l /sys/class/graphics/fb0/blank 2>/dev/null || true; \
            umount -l /sys/class/backlight/backlight_lcd/brightness 2>/dev/null || true; \
            systemctl enable --now switch_ui_app.service && \
            sleep 2 && \
            systemctl is-active switch_ui_app.service message_bus.service"
        echo "Stock Brilliant UI restored cleanly on ${PANEL_IP}."
        ;;

    status)
        ssh "root@${PANEL_IP}" "systemctl is-active message_bus.service switch_ui_app.service brilliant-nspanel.service || true; \
            ps aux | grep -E 'qmlscene|brilliant_ns_hw|switch-ui' | grep -v grep || true; \
            free -m"
        ;;

    screenshot)
        OUT_PNG="${3:-panel_${PANEL_IP}.png}"
        ssh "root@${PANEL_IP}" "/usr/bin/python3.10 -c 'import urllib.request, sys; sys.stdout.buffer.write(urllib.request.urlopen(\"http://127.0.0.1:8765/screenshot.png\", timeout=5).read())'" > "${OUT_PNG}"
        echo "Saved live 720x1280 /dev/fb0 PNG screenshot to ${OUT_PNG}"
        ;;

    *)
        usage
        exit 1
        ;;
esac
