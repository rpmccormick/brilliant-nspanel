import QtQuick 2.15

Rectangle {
    id: root
    width: 720
    height: 1280
    color: "#070B12"

    // --- Runtime Endpoints (populated dynamically from 127.0.0.1:8765/health) ---
    property string hwUrl: "http://127.0.0.1:8765"
    property string hubUrl: ""
    property string panelId: "living"
    property string panelBadge: "WALL PANEL"
    property string layoutKind: "living"   // "living" (hero + dual sliders) or "entry" (camera + lock/foyer)
    property bool autoMotionPopup: false
    property bool screenAwake: true
    property int activeTab: 0

    // --- Live Header & Climate State ---
    property string clockTime: "--:--"
    property string clockDate: "---"
    property string wxTemp: "--"
    property string wxCond: ""
    property bool climateEnabled: false
    property int climateCurrent: 70
    property int climateTarget: 70
    property string climateAction: "idle"
    property int climateMin: 64
    property int climateMax: 76

    // --- Dynamic Config-Driven State ---
    property var heroLeft: ({ "title": "TV Backlight", "subtitle_off": "OFF", "on": false, "pct": 0, "presets": [0, 25, 60, 85] })
    property var heroRight: ({ "title": "Ambient Stage", "subtitle": "OFF", "on": false, "selected_option": "", "options": [] })
    property var slidersList: []
    property var tilesList: []
    property var houseTilesList: []
    property var camerasList: []

    property bool hasLock: false
    property bool doorLocked: true
    property bool doorOpen: false
    property bool porchOn: false

    // --- Camera & Motion Overlay State ---
    property string homeCamSlug: ""
    property bool fullscreenCamOpen: false
    property bool fullscreenIsMotionAlert: false
    property string fullscreenCamSlug: ""
    property string motionLabel: "CAMERA MOTION"
    property bool motionUrgent: false
    property int motionRemainingS: 0
    property int lastMotionSeq: 0
    property int dismissedMotionSeq: 0
    property int camFrameTick: 0
    property int panelBrightness: 14
    property bool confirmStockUi: false
    property bool confirmLockToggle: false
    property double suppressSyncUntil: 0

    function nowMs() { return Date.now(); }

    function postJson(url, payload, cb) {
        var xhr = new XMLHttpRequest();
        xhr.open("POST", url);
        xhr.setRequestHeader("Content-Type", "application/json");
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE && cb) {
                try { cb(JSON.parse(xhr.responseText)); } catch (e) { cb(null); }
            }
        };
        xhr.send(JSON.stringify(payload || {}));
    }

    function sendAction(payload) {
        if (!hubUrl) return;
        payload.panel = panelId;
        suppressSyncUntil = nowMs() + 1800;
        wakeScreen(false);
        postJson(hubUrl + "/v1/panel/action", payload, function(_res) {
            pollTimer.restart();
            pollState();
        });
    }

    function wakeScreen(isAlert) {
        screenAwake = true;
        postJson(hwUrl + "/wake", {
            "level": isAlert ? 15 : panelBrightness,
            "hold_s": isAlert ? 45 : 55,
            "alert": !!isAlert
        });
    }

    function pollLocalHw() {
        var xhr = new XMLHttpRequest();
        xhr.open("GET", hwUrl + "/health");
        xhr.onreadystatechange = function() {
            if (xhr.readyState === XMLHttpRequest.DONE && xhr.status === 200) {
                try {
                    var d = JSON.parse(xhr.responseText);
                    if (d.panel) panelId = String(d.panel);
                    if (d.hub_url) hubUrl = String(d.hub_url);
                    if (typeof d.awake === "boolean") screenAwake = d.awake;
                    if (d.active_level) panelBrightness = d.active_level;
                } catch (e) {}
                if (hubUrl) pollState();
            }
        };
        xhr.send();
    }

    function pollState() {
        if (!hubUrl) return;
        var xhr = new XMLHttpRequest();
        xhr.open("GET", hubUrl + "/v1/panel/state?panel=" + encodeURIComponent(panelId));
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE || xhr.status !== 200) return;
            try {
                var d = JSON.parse(xhr.responseText);
                if (!d || !d.ok) return;

                panelBadge = d.badge || panelBadge;
                layoutKind = d.layout || "living";
                autoMotionPopup = !!d.auto_motion_popup;
                clockTime = d.clock_time || clockTime;
                clockDate = d.clock_date || clockDate;

                if (d.weather) {
                    wxTemp = String(d.weather.temp);
                    wxCond = d.weather.condition || "";
                }
                if (d.climate) {
                    climateEnabled = !!d.climate.enabled;
                    climateCurrent = d.climate.current || 70;
                    climateTarget = d.climate.target || 70;
                    climateAction = d.climate.action || "idle";
                    climateMin = d.climate.min_temp || 64;
                    climateMax = d.climate.max_temp || 76;
                }
                if (d.cameras) {
                    camerasList = d.cameras;
                    if (!homeCamSlug && d.cameras.length > 0) {
                        homeCamSlug = d.default_camera || d.cameras[0].slug;
                    }
                }
                if (nowMs() >= suppressSyncUntil) {
                    if (d.hero_left) heroLeft = d.hero_left;
                    if (d.hero_right) heroRight = d.hero_right;
                    if (d.sliders) slidersList = d.sliders;
                    if (d.tiles) tilesList = d.tiles;
                    if (d.house_tiles) houseTilesList = d.house_tiles;
                    if (d.front_door) {
                        hasLock = !!d.front_door.has_lock;
                        doorLocked = !!d.front_door.locked;
                        doorOpen = !!d.front_door.door_open;
                        porchOn = !!d.front_door.porch_on;
                    }
                }
                if (d.pir_motion) wakeScreen(false);

                if (autoMotionPopup && d.motion_alert && d.motion_alert.active) {
                    var aseq = d.motion_alert.seq || 0;
                    motionLabel = d.motion_alert.label || "CAMERA MOTION";
                    motionUrgent = !!d.motion_alert.urgent;
                    motionRemainingS = d.motion_alert.remaining_s || 0;
                    if (aseq !== dismissedMotionSeq) {
                        if (!fullscreenCamOpen || aseq !== lastMotionSeq) {
                            fullscreenCamSlug = d.motion_alert.cam || homeCamSlug;
                            homeCamSlug = fullscreenCamSlug;
                            fullscreenCamOpen = true;
                            fullscreenIsMotionAlert = true;
                            lastMotionSeq = aseq;
                            wakeScreen(true);
                        }
                    }
                } else if (fullscreenIsMotionAlert && (!d.motion_alert || !d.motion_alert.active)) {
                    fullscreenIsMotionAlert = false;
                    fullscreenCamOpen = false;
                }
            } catch (e) {}
        };
        xhr.send();
    }

    function isPortraitCam(slug) {
        for (var i = 0; i < camerasList.length; i++) {
            if (camerasList[i].slug === slug) return !!camerasList[i].portrait;
        }
        return false;
    }

    function camTitleFor(slug) {
        for (var i = 0; i < camerasList.length; i++) {
            if (camerasList[i].slug === slug) return camerasList[i].title;
        }
        return slug.toUpperCase();
    }

    Component.onCompleted: pollLocalHw()

    // Adaptive polling: 650ms when awake, 2200ms when idle/dimmed (still catches motion alerts rapidly)
    Timer {
        id: pollTimer
        interval: (root.screenAwake || root.fullscreenCamOpen) ? 650 : 2200
        running: true
        repeat: true
        onTriggered: pollState()
    }

    Timer {
        id: hwSyncTimer
        interval: 4000
        running: true
        repeat: true
        onTriggered: pollLocalHw()
    }

    // Zero wasted camera JPEG decodes when panel backlight is dimmed/asleep!
    Timer {
        id: camRefreshTimer
        interval: root.fullscreenCamOpen ? 340 : 1400
        running: root.screenAwake && (root.fullscreenCamOpen || root.activeTab === 1 || (root.layoutKind === "entry" && root.activeTab === 0))
        repeat: true
        onTriggered: root.camFrameTick = (root.camFrameTick + 1) % 100000
    }

    Timer {
        interval: 4500
        running: root.confirmStockUi || root.confirmLockToggle
        repeat: false
        onTriggered: {
            root.confirmStockUi = false;
            root.confirmLockToggle = false;
        }
    }

    // =========================================================================
    // VECTOR ICONS (Zero Unicode Emoji Font Dependency on Embedded Yocto Linux)
    // =========================================================================
    component VectorIcon: Canvas {
        property string kind: "bulb"
        property color strokeColor: "#F8FAFC"
        width: 34; height: 34
        onKindChanged: requestPaint()
        onStrokeColorChanged: requestPaint()
        onPaint: {
            var ctx = getContext("2d");
            ctx.reset();
            ctx.strokeStyle = strokeColor;
            ctx.fillStyle = strokeColor;
            ctx.lineWidth = 2.6;
            ctx.lineCap = "round";
            ctx.lineJoin = "round";

            if (kind === "ambiled") {
                ctx.strokeRect(6, 8, 22, 15);
                ctx.beginPath();
                ctx.moveTo(12, 27); ctx.lineTo(22, 27);
                ctx.moveTo(17, 23); ctx.lineTo(17, 27);
                ctx.moveTo(3, 6); ctx.lineTo(5, 8);
                ctx.moveTo(31, 6); ctx.lineTo(29, 8);
                ctx.moveTo(17, 2); ctx.lineTo(17, 5);
                ctx.stroke();
            } else if (kind === "atmosphere") {
                ctx.strokeRect(5, 7, 24, 19);
                ctx.beginPath(); ctx.arc(12, 13, 2.2, 0, Math.PI * 2); ctx.fill();
                ctx.beginPath();
                ctx.moveTo(7, 24); ctx.lineTo(14, 17); ctx.lineTo(19, 21); ctx.lineTo(23, 16); ctx.lineTo(28, 24);
                ctx.stroke();
            } else if (kind === "bulb") {
                ctx.beginPath();
                ctx.arc(17, 13, 7.5, Math.PI * 0.82, Math.PI * 0.18, false);
                ctx.lineTo(20, 22); ctx.lineTo(14, 22); ctx.closePath();
                ctx.stroke();
                ctx.beginPath();
                ctx.moveTo(14, 26); ctx.lineTo(20, 26);
                ctx.moveTo(15, 29); ctx.lineTo(19, 29);
                ctx.stroke();
            } else if (kind === "camera") {
                ctx.strokeRect(4, 9, 26, 18);
                ctx.beginPath(); ctx.arc(17, 18, 5.2, 0, Math.PI * 2); ctx.stroke();
                ctx.fillRect(23, 12, 3, 3);
            } else if (kind === "lock") {
                ctx.strokeRect(8, 15, 18, 14);
                ctx.beginPath(); ctx.arc(17, 15, 5.5, Math.PI, 0, false); ctx.stroke();
                ctx.beginPath(); ctx.arc(17, 22, 2.0, 0, Math.PI * 2); ctx.fill();
            } else if (kind === "unlock") {
                ctx.strokeRect(8, 15, 18, 14);
                ctx.beginPath(); ctx.arc(14, 13, 5.5, Math.PI, -0.2, false); ctx.stroke();
            } else if (kind === "roof") {
                ctx.beginPath(); ctx.moveTo(3, 19); ctx.lineTo(17, 7); ctx.lineTo(31, 19); ctx.stroke();
                for (var i = 0; i < 5; i++) {
                    ctx.beginPath(); ctx.arc(7 + i * 5, 23, 1.8, 0, Math.PI * 2); ctx.fill();
                }
            } else if (kind === "sun") {
                ctx.beginPath(); ctx.arc(17, 17, 6, 0, Math.PI * 2); ctx.stroke();
                for (var a = 0; a < 8; a++) {
                    var rad = a * Math.PI / 4;
                    ctx.beginPath();
                    ctx.moveTo(17 + Math.cos(rad) * 9.5, 17 + Math.sin(rad) * 9.5);
                    ctx.lineTo(17 + Math.cos(rad) * 13, 17 + Math.sin(rad) * 13);
                    ctx.stroke();
                }
            } else if (kind === "moon") {
                ctx.beginPath();
                ctx.arc(18, 17, 8.5, 0.4, Math.PI * 1.55, false);
                ctx.arc(22, 14, 7.0, Math.PI * 1.45, 0.5, true);
                ctx.stroke();
            } else if (kind === "power") {
                ctx.beginPath(); ctx.moveTo(17, 6); ctx.lineTo(17, 17); ctx.stroke();
                ctx.beginPath(); ctx.arc(17, 18, 8.5, -Math.PI * 0.32, Math.PI * 1.32, false); ctx.stroke();
            } else if (kind === "home") {
                ctx.beginPath();
                ctx.moveTo(5, 17); ctx.lineTo(17, 6); ctx.lineTo(29, 17);
                ctx.moveTo(9, 15); ctx.lineTo(9, 28); ctx.lineTo(25, 28); ctx.lineTo(25, 15);
                ctx.stroke();
            } else if (kind === "settings") {
                ctx.beginPath();
                ctx.moveTo(6, 10); ctx.lineTo(28, 10);
                ctx.moveTo(6, 17); ctx.lineTo(28, 17);
                ctx.moveTo(6, 24); ctx.lineTo(28, 24);
                ctx.stroke();
                ctx.fillRect(11, 7, 4, 6);
                ctx.fillRect(20, 14, 4, 6);
                ctx.fillRect(13, 21, 4, 6);
            }
        }
    }

    // =========================================================================
    // DOUBLE-BUFFERED FLICKER-FREE CAMERA VIEWPORT
    // =========================================================================
    component LiveCamBox: Rectangle {
        id: camBox
        property string camSlug: ""
        property int tick: 0
        property bool fastMode: false
        property int fillKind: Image.PreserveAspectCrop
        color: "#04070D"
        clip: true
        radius: 16

        property bool useFrontA: true
        property string activeUrl: (root.hubUrl && camSlug)
                                   ? (root.hubUrl + "/v1/panel/cam/" + camSlug + ".jpg?fast=" + (fastMode ? "1" : "0") + "&t=" + tick)
                                   : ""

        onActiveUrlChanged: {
            if (!activeUrl) return;
            if (useFrontA) imgB.source = activeUrl;
            else imgA.source = activeUrl;
        }

        Image {
            id: imgA
            anchors.fill: parent
            fillMode: camBox.fillKind
            cache: false
            asynchronous: true
            visible: camBox.useFrontA || imgB.status !== Image.Ready
            source: (root.hubUrl && camBox.camSlug) ? (root.hubUrl + "/v1/panel/cam/" + camBox.camSlug + ".jpg?init=1") : ""
            onStatusChanged: if (status === Image.Ready && !camBox.useFrontA) camBox.useFrontA = true
        }

        Image {
            id: imgB
            anchors.fill: parent
            fillMode: camBox.fillKind
            cache: false
            asynchronous: true
            visible: !camBox.useFrontA || imgA.status !== Image.Ready
            onStatusChanged: if (status === Image.Ready && camBox.useFrontA) camBox.useFrontA = false
        }
    }

    component LightTile: Rectangle {
        id: ltile
        property string title: "Light"
        property string subText: ""
        property bool activeOn: false
        property color accentColor: "#F59E0B"
        property string iconKind: "bulb"
        signal tapped()

        radius: 18
        color: activeOn ? Qt.rgba(accentColor.r, accentColor.g, accentColor.b, 0.18) : "#111827"
        border.width: activeOn ? 2 : 1
        border.color: activeOn ? accentColor : "#1E293B"
        scale: tileMa.pressed ? 0.97 : 1.0
        Behavior on scale { NumberAnimation { duration: 90 } }

        Row {
            anchors.fill: parent; anchors.margins: 16; spacing: 14
            Rectangle {
                width: 52; height: 52; radius: 14; anchors.verticalCenter: parent.verticalCenter
                color: ltile.activeOn ? ltile.accentColor : "#1E293B"
                VectorIcon {
                    anchors.centerIn: parent
                    kind: ltile.iconKind
                    strokeColor: ltile.activeOn ? "#070B12" : "#94A3B8"
                }
            }
            Column {
                anchors.verticalCenter: parent.verticalCenter; spacing: 3; width: parent.width - 76
                Text { text: ltile.title; color: "#F8FAFC"; font.pixelSize: 22; font.bold: true; elide: Text.ElideRight; width: parent.width }
                Text {
                    text: ltile.subText !== "" ? ltile.subText : (ltile.activeOn ? "ON" : "OFF")
                    color: ltile.activeOn ? ltile.accentColor : "#64748B"
                    font.pixelSize: 16; font.bold: true; elide: Text.ElideRight; width: parent.width
                }
            }
        }
        MouseArea { id: tileMa; anchors.fill: parent; onClicked: ltile.tapped() }
    }

    // =========================================================================
    // TOP HEADER BAR (88px)
    // =========================================================================
    Rectangle {
        x: 0; y: 0; width: 720; height: 88; color: "#0B111E"
        Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: "#1E293B" }

        Row {
            anchors.left: parent.left; anchors.leftMargin: 22; anchors.verticalCenter: parent.verticalCenter; spacing: 14
            Text { text: root.clockTime; color: "#F8FAFC"; font.pixelSize: 34; font.bold: true; anchors.verticalCenter: parent.verticalCenter }
            Column {
                anchors.verticalCenter: parent.verticalCenter; spacing: 1
                Text { text: root.clockDate; color: "#94A3B8"; font.pixelSize: 14; font.bold: true }
                Text { text: root.panelBadge; color: "#38BDF8"; font.pixelSize: 13; font.bold: true }
            }
        }

        Row {
            anchors.right: parent.right; anchors.rightMargin: 22; anchors.verticalCenter: parent.verticalCenter; spacing: 10
            Rectangle {
                height: 44; width: wxRow.width + 24; radius: 12; color: "#131C2E"; border.color: "#1E293B"
                Row {
                    id: wxRow; anchors.centerIn: parent; spacing: 8
                    Text { text: root.wxTemp + "°"; color: "#F8FAFC"; font.pixelSize: 20; font.bold: true }
                    Text { text: root.wxCond; color: "#94A3B8"; font.pixelSize: 15; anchors.verticalCenter: parent.verticalCenter }
                }
            }
            Rectangle {
                visible: root.climateEnabled
                height: 44; width: 92; radius: 12
                color: root.climateAction === "heating" ? "#3B1D0E" : "#131C2E"
                border.color: root.climateAction === "heating" ? "#F97316" : "#1E293B"
                Text {
                    anchors.centerIn: parent
                    text: "IN " + root.climateCurrent + "°"
                    color: root.climateAction === "heating" ? "#FDBA74" : "#E2E8F0"
                    font.pixelSize: 18; font.bold: true
                }
                MouseArea { anchors.fill: parent; onClicked: root.activeTab = 2 }
            }
        }
    }

    // =========================================================================
    // TAB 0 (LAYOUT = "living"): HERO CARDS + DUAL SLIDERS + SCENES + ROOMS
    // =========================================================================
    Item {
        x: 20; y: 104; width: 680; height: 1064
        visible: root.activeTab === 0 && root.layoutKind === "living"

        Row {
            x: 0; y: 0; width: 680; height: 226; spacing: 16

            // Left Hero Card (e.g. TV AmbiLED / Bias Light)
            Rectangle {
                width: 332; height: 226; radius: 22
                color: root.heroLeft.on ? "#1E1235" : "#111827"
                border.width: root.heroLeft.on ? 2.5 : 1.5
                border.color: root.heroLeft.on ? "#A855F7" : "#1E293B"

                Item {
                    x: 0; y: 0; width: parent.width; height: 152
                    Row {
                        x: 18; y: 18; spacing: 14
                        Rectangle {
                            width: 58; height: 58; radius: 16
                            color: root.heroLeft.on ? "#A855F7" : "#1E293B"
                            VectorIcon { anchors.centerIn: parent; kind: "ambiled"; strokeColor: root.heroLeft.on ? "#FFFFFF" : "#94A3B8" }
                        }
                        Column {
                            anchors.verticalCenter: parent.verticalCenter; spacing: 3
                            Text { text: root.heroLeft.title || "TV Backlight"; color: "#F8FAFC"; font.pixelSize: 24; font.bold: true }
                            Text {
                                text: root.heroLeft.on ? (root.heroLeft.pct + "% · Active") : (root.heroLeft.subtitle_off || "OFF")
                                color: root.heroLeft.on ? "#D8B4FE" : "#64748B"; font.pixelSize: 16; font.bold: true
                            }
                        }
                    }
                    MouseArea {
                        anchors.fill: parent
                        onClicked: {
                            var nxt = root.heroLeft.on ? 0 : 25;
                            root.sendAction({ "action": "set_hero_left", "pct": nxt });
                        }
                    }
                }

                Row {
                    x: 14; y: 160; spacing: 8
                    Repeater {
                        model: root.heroLeft.presets || [0, 25, 60, 85]
                        delegate: Rectangle {
                            width: 70; height: 50; radius: 12
                            property bool sel: (modelData === 0 && !root.heroLeft.on) || (root.heroLeft.on && Math.abs((root.heroLeft.pct || 0) - modelData) <= 10 && modelData > 0)
                            color: sel ? "#A855F7" : "#1B2436"
                            border.color: sel ? "#E9D5FF" : "#2D3B54"
                            Text { anchors.centerIn: parent; text: modelData === 0 ? "OFF" : (modelData + "%"); color: "#FFFFFF"; font.pixelSize: 16; font.bold: true }
                            MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_hero_left", "pct": modelData }) }
                        }
                    }
                }
            }

            // Right Hero Card (e.g. Ambient Photo/Media Stage + Target Selector)
            Rectangle {
                width: 332; height: 226; radius: 22
                color: root.heroRight.on ? "#0C2938" : "#111827"
                border.width: root.heroRight.on ? 2.5 : 1.5
                border.color: root.heroRight.on ? "#38BDF8" : "#1E293B"

                Item {
                    x: 0; y: 0; width: parent.width; height: 152
                    Row {
                        x: 18; y: 18; spacing: 14
                        Rectangle {
                            width: 58; height: 58; radius: 16
                            color: root.heroRight.on ? "#38BDF8" : "#1E293B"
                            VectorIcon { anchors.centerIn: parent; kind: "atmosphere"; strokeColor: root.heroRight.on ? "#070B12" : "#94A3B8" }
                        }
                        Column {
                            anchors.verticalCenter: parent.verticalCenter; spacing: 3; width: 220
                            Text { text: root.heroRight.title || "Ambient Stage"; color: "#F8FAFC"; font.pixelSize: 24; font.bold: true; elide: Text.ElideRight; width: parent.width }
                            Text { text: root.heroRight.subtitle || "OFF"; color: root.heroRight.on ? "#7DD3FC" : "#64748B"; font.pixelSize: 16; font.bold: true; elide: Text.ElideRight; width: parent.width }
                        }
                    }
                    MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "toggle_hero_right" }) }
                }

                Row {
                    x: 14; y: 160; spacing: 8
                    Repeater {
                        model: root.heroRight.options || []
                        delegate: Rectangle {
                            width: 148; height: 50; radius: 12
                            property bool sel: root.heroRight.selected_option === modelData.option
                            color: sel ? "#0284C7" : "#1B2436"
                            border.color: sel ? "#7DD3FC" : "#2D3B54"
                            Text { anchors.centerIn: parent; text: modelData.label; color: parent.sel ? "#FFFFFF" : "#94A3B8"; font.pixelSize: 15; font.bold: true }
                            MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_hero_right_option", "option": modelData.option }) }
                        }
                    }
                }
            }
        }

        // Dynamic Slider Cards (Synced with Physical Sliders + Touch-Draggable)
        Column {
            x: 0; y: 244; width: 680; spacing: 14
            Repeater {
                model: root.slidersList
                delegate: Rectangle {
                    width: 680; height: 148; radius: 20; color: "#111827"
                    property color acc: modelData.accent || "#F59E0B"
                    property int curPct: modelData.pct || 0
                    border.width: curPct > 0 ? 2 : 1
                    border.color: curPct > 0 ? acc : "#1E293B"

                    Row {
                        x: 20; y: 14; height: 44
                        Text { text: modelData.title; color: "#F8FAFC"; font.pixelSize: 23; font.bold: true; anchors.verticalCenter: parent.verticalCenter }
                        Text { text: "  " + (modelData.hint || ""); color: "#64748B"; font.pixelSize: 15; font.bold: true; anchors.verticalCenter: parent.verticalCenter }
                    }

                    Text {
                        anchors.right: parent.right; anchors.rightMargin: 22; y: 18
                        text: parent.curPct > 0 ? (parent.curPct + "%") : "OFF"
                        color: parent.curPct > 0 ? parent.acc : "#64748B"
                        font.pixelSize: 26; font.bold: true
                    }

                    Rectangle {
                        id: sTrack
                        x: 20; y: 74; width: 640; height: 54; radius: 15; color: "#1B2436"; clip: true
                        Rectangle {
                            width: Math.max(0, Math.min(parent.width, parent.width * parent.parent.curPct / 100.0))
                            height: parent.height; radius: 15; color: parent.parent.acc
                            Behavior on width { NumberAnimation { duration: 160; easing.type: Easing.OutCubic } }
                        }
                        MouseArea {
                            anchors.fill: parent
                            onReleased: {
                                var pct = Math.round(Math.max(0, Math.min(100, (mouse.x / sTrack.width) * 100)));
                                if (pct < 5) pct = 0;
                                root.sendAction({ "action": "set_slider", "slider_id": modelData.id, "pct": pct });
                            }
                        }
                    }
                }
            }
        }

        // Quick Scene Strip
        Row {
            x: 0; y: 570; width: 680; height: 82; spacing: 14
            Rectangle {
                width: 217; height: 82; radius: 18; color: "#14243A"; border.color: "#38BDF8"; border.width: 1.5
                Row { anchors.centerIn: parent; spacing: 10; VectorIcon { kind: "sun"; strokeColor: "#7DD3FC"; width: 28; height: 28 } Text { text: "Reading Bright"; color: "#F8FAFC"; font.pixelSize: 19; font.bold: true; anchors.verticalCenter: parent.verticalCenter } }
                MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "reading_bright" }) }
            }
            Rectangle {
                width: 217; height: 82; radius: 18; color: "#241A10"; border.color: "#F59E0B"; border.width: 1.5
                Row { anchors.centerIn: parent; spacing: 10; VectorIcon { kind: "moon"; strokeColor: "#FBBF24"; width: 28; height: 28 } Text { text: "Warm Relax"; color: "#F8FAFC"; font.pixelSize: 19; font.bold: true; anchors.verticalCenter: parent.verticalCenter } }
                MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "warm_relax" }) }
            }
            Rectangle {
                width: 218; height: 82; radius: 18; color: "#2C1218"; border.color: "#F43F5E"; border.width: 1.5
                Row { anchors.centerIn: parent; spacing: 10; VectorIcon { kind: "power"; strokeColor: "#FB7185"; width: 28; height: 28 } Text { text: "Media Off"; color: "#F8FAFC"; font.pixelSize: 19; font.bold: true; anchors.verticalCenter: parent.verticalCenter } }
                MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "media_off" }) }
            }
        }

        // 2x3 Room Tiles Grid
        Grid {
            x: 0; y: 668; columns: 2; rowSpacing: 14; columnSpacing: 16
            Repeater {
                model: root.tilesList
                delegate: LightTile {
                    width: 332; height: 118
                    title: modelData.title
                    activeOn: !!modelData.on
                    accentColor: modelData.accent || "#F59E0B"
                    iconKind: modelData.icon || "bulb"
                    onTapped: root.sendAction({ "action": "toggle_entity", "entity_id": modelData.entity_id })
                }
            }
        }
    }

    // =========================================================================
    // TAB 0 (LAYOUT = "entry"): MULTI-CAM DECK + LOCK/PORCH + FOYER GRID
    // =========================================================================
    Item {
        x: 20; y: 104; width: 680; height: 1064
        visible: root.activeTab === 0 && root.layoutKind === "entry"

        Rectangle {
            x: 0; y: 0; width: 680; height: 472; radius: 22; color: "#0E1524"; border.color: "#1E293B"; border.width: 1.5
            Row {
                x: 14; y: 12; spacing: 10
                Repeater {
                    model: root.camerasList
                    delegate: Rectangle {
                        width: 210; height: 46; radius: 12
                        property bool sel: root.homeCamSlug === modelData.slug
                        color: sel ? "#0284C7" : "#182235"
                        border.color: sel ? "#7DD3FC" : "#28354D"
                        Text { anchors.centerIn: parent; text: modelData.title.toUpperCase(); color: parent.sel ? "#FFFFFF" : "#94A3B8"; font.pixelSize: 15; font.bold: true; elide: Text.ElideRight; width: 194; horizontalAlignment: Text.AlignHCenter }
                        MouseArea { anchors.fill: parent; onClicked: { root.wakeScreen(false); root.homeCamSlug = modelData.slug; } }
                    }
                }
            }

            LiveCamBox {
                x: 14; y: 68; width: 652; height: 390
                camSlug: root.homeCamSlug
                tick: root.camFrameTick
                MouseArea {
                    anchors.fill: parent
                    onClicked: {
                        root.wakeScreen(false);
                        root.fullscreenCamSlug = root.homeCamSlug;
                        root.fullscreenIsMotionAlert = false;
                        root.fullscreenCamOpen = true;
                    }
                }
            }
        }

        Row {
            x: 0; y: 488; width: 680; height: 132; spacing: 16
            Rectangle {
                width: 332; height: 132; radius: 20
                color: root.doorLocked ? "#0B261E" : "#321216"
                border.width: 2; border.color: root.doorLocked ? "#10B981" : "#EF4444"
                Row {
                    anchors.fill: parent; anchors.margins: 18; spacing: 14
                    Rectangle {
                        width: 58; height: 58; radius: 16; anchors.verticalCenter: parent.verticalCenter
                        color: root.doorLocked ? "#10B981" : "#EF4444"
                        VectorIcon { anchors.centerIn: parent; kind: root.doorLocked ? "lock" : "unlock"; strokeColor: "#070B12" }
                    }
                    Column {
                        anchors.verticalCenter: parent.verticalCenter; spacing: 4
                        Text { text: root.confirmLockToggle ? "TAP AGAIN TO CONFIRM" : (root.doorLocked ? "DOOR LOCKED" : "DOOR UNLOCKED"); color: "#F8FAFC"; font.pixelSize: 20; font.bold: true }
                        Text { text: root.doorOpen ? "Door Open" : "Door Closed · Tap 2x"; color: root.doorLocked ? "#6EE7B7" : "#FCA5A5"; font.pixelSize: 15; font.bold: true }
                    }
                }
                MouseArea {
                    anchors.fill: parent
                    onClicked: {
                        if (!root.confirmLockToggle) root.confirmLockToggle = true;
                        else { root.confirmLockToggle = false; root.sendAction({ "action": "toggle_lock" }); }
                    }
                }
            }

            Rectangle {
                width: 332; height: 132; radius: 20
                color: root.porchOn ? "#2B200D" : "#111827"
                border.width: root.porchOn ? 2 : 1.5; border.color: root.porchOn ? "#F59E0B" : "#1E293B"
                Row {
                    anchors.fill: parent; anchors.margins: 18; spacing: 14
                    Rectangle {
                        width: 58; height: 58; radius: 16; anchors.verticalCenter: parent.verticalCenter
                        color: root.porchOn ? "#F59E0B" : "#1E293B"
                        VectorIcon { anchors.centerIn: parent; kind: "sun"; strokeColor: root.porchOn ? "#070B12" : "#FBBF24" }
                    }
                    Column {
                        anchors.verticalCenter: parent.verticalCenter; spacing: 4
                        Text { text: "Porch & Entry 100%"; color: "#F8FAFC"; font.pixelSize: 21; font.bold: true }
                        Text { text: root.porchOn ? "Front Lights Active" : "Tap to Illuminate"; color: root.porchOn ? "#FCD34D" : "#94A3B8"; font.pixelSize: 15; font.bold: true }
                    }
                }
                MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "porch_boost" }) }
            }
        }

        Grid {
            x: 0; y: 638; columns: 2; rowSpacing: 14; columnSpacing: 16
            Repeater {
                model: root.tilesList
                delegate: LightTile {
                    width: 332; height: 126
                    title: modelData.title
                    activeOn: !!modelData.on
                    accentColor: modelData.accent || "#F59E0B"
                    iconKind: modelData.icon || "bulb"
                    onTapped: root.sendAction({ "action": "toggle_entity", "entity_id": modelData.entity_id })
                }
            }
        }
    }

    // =========================================================================
    // TAB 1: ALL CAMERAS STACK
    // =========================================================================
    Column {
        x: 20; y: 102; width: 680; spacing: 14
        visible: root.activeTab === 1

        Repeater {
            model: root.camerasList
            delegate: Rectangle {
                width: 680; height: 338; radius: 20; color: "#111827"; border.color: "#1E293B"; border.width: 1.5; clip: true
                LiveCamBox { anchors.fill: parent; anchors.margins: 6; camSlug: modelData.slug; tick: root.camFrameTick }
                Rectangle {
                    x: 18; y: 16; height: 38; width: cTxt.width + 26; radius: 10; color: "#CC070B12"; border.color: "#334155"
                    Text { id: cTxt; anchors.centerIn: parent; text: modelData.title; color: "#F8FAFC"; font.pixelSize: 17; font.bold: true }
                }
                MouseArea {
                    anchors.fill: parent
                    onClicked: {
                        root.wakeScreen(false);
                        root.fullscreenCamSlug = modelData.slug;
                        root.fullscreenIsMotionAlert = false;
                        root.fullscreenCamOpen = true;
                    }
                }
            }
        }
    }

    // =========================================================================
    // TAB 2: CLIMATE, BRIGHTNESS & 2-TAP STOCK BRILLIANT UI RESTORE
    // =========================================================================
    Column {
        x: 20; y: 106; width: 680; spacing: 16
        visible: root.activeTab === 2

        Rectangle {
            visible: root.climateEnabled
            width: 680; height: 154; radius: 22; color: "#111827"; border.color: "#1E293B"; border.width: 1.5
            Column {
                x: 24; anchors.verticalCenter: parent.verticalCenter; spacing: 6
                Text { text: "Thermostat"; color: "#F8FAFC"; font.pixelSize: 24; font.bold: true }
                Text { text: "Indoor " + root.climateCurrent + "°  ·  Target " + root.climateTarget + "°"; color: "#94A3B8"; font.pixelSize: 18; font.bold: true }
            }
            Row {
                anchors.right: parent.right; anchors.rightMargin: 24; anchors.verticalCenter: parent.verticalCenter; spacing: 14
                Rectangle {
                    width: 82; height: 82; radius: 18; color: "#1E293B"
                    Text { anchors.centerIn: parent; text: "−"; color: "#F8FAFC"; font.pixelSize: 40; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_climate_temp", "temperature": Math.max(root.climateMin, root.climateTarget - 1) }) }
                }
                Rectangle {
                    width: 82; height: 82; radius: 18; color: "#1E293B"
                    Text { anchors.centerIn: parent; text: "+"; color: "#F8FAFC"; font.pixelSize: 40; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_climate_temp", "temperature": Math.min(root.climateMax, root.climateTarget + 1) }) }
                }
            }
        }

        Grid {
            columns: 2; rowSpacing: 14; columnSpacing: 16
            Repeater {
                model: root.houseTilesList
                delegate: LightTile {
                    width: 332; height: 122
                    title: modelData.title
                    activeOn: !!modelData.on
                    accentColor: modelData.accent || "#38BDF8"
                    iconKind: modelData.icon || "bulb"
                    onTapped: root.sendAction({ "action": "toggle_entity", "entity_id": modelData.entity_id })
                }
            }
            LightTile {
                width: 332; height: 122
                title: "All Main Lights Off"
                subText: "Tap to Turn Off"
                activeOn: false
                accentColor: "#F43F5E"
                iconKind: "power"
                onTapped: root.sendAction({ "action": "all_off" })
            }
        }

        Rectangle {
            width: 680; height: 132; radius: 20; color: "#111827"; border.color: "#1E293B"
            Text { x: 22; y: 14; text: "Screen Brightness (" + Math.round(root.panelBrightness * 100 / 15) + "%)"; color: "#F8FAFC"; font.pixelSize: 21; font.bold: true }
            Row {
                x: 22; y: 60; spacing: 12
                Repeater {
                    model: [
                        { "lbl": "Sleep", "lvl": 0 },
                        { "lbl": "25%", "lvl": 4 },
                        { "lbl": "60%", "lvl": 9 },
                        { "lbl": "85%", "lvl": 13 },
                        { "lbl": "100%", "lvl": 15 }
                    ]
                    delegate: Rectangle {
                        width: 118; height: 52; radius: 12
                        property bool sel: modelData.lvl > 0 && Math.abs(root.panelBrightness - modelData.lvl) <= 1
                        color: sel ? "#38BDF8" : "#1E293B"
                        Text { anchors.centerIn: parent; text: modelData.lbl; color: parent.sel ? "#070B12" : "#E2E8F0"; font.pixelSize: 18; font.bold: true }
                        MouseArea {
                            anchors.fill: parent
                            onClicked: {
                                if (modelData.lvl === 0) root.postJson(root.hwUrl + "/sleep", {});
                                else { root.panelBrightness = modelData.lvl; root.postJson(root.hwUrl + "/brightness", { "level": modelData.lvl }); }
                            }
                        }
                    }
                }
            }
        }

        Rectangle {
            width: 680; height: 84; radius: 18
            color: root.confirmStockUi ? "#451A03" : "#131B2B"
            border.color: root.confirmStockUi ? "#F59E0B" : "#334155"; border.width: 1.5
            Text {
                anchors.centerIn: parent
                text: root.confirmStockUi ? "TAP AGAIN TO RESTORE STOCK BRILLIANT UI" : "Restore Stock Brilliant UI (2-Tap Safety)"
                color: root.confirmStockUi ? "#FDE68A" : "#94A3B8"
                font.pixelSize: 20; font.bold: true
            }
            MouseArea {
                anchors.fill: parent
                onClicked: {
                    if (!root.confirmStockUi) root.confirmStockUi = true;
                    else { root.confirmStockUi = false; root.postJson(root.hwUrl + "/stock_ui", {}); }
                }
            }
        }
    }

    // =========================================================================
    // BOTTOM DOCK (96px)
    // =========================================================================
    Rectangle {
        x: 0; y: 1184; width: 720; height: 96; color: "#0B111E"
        Rectangle { anchors.top: parent.top; width: parent.width; height: 1; color: "#1E293B" }
        Row {
            anchors.centerIn: parent; spacing: 16
            Repeater {
                model: [
                    { "idx": 0, "lbl": root.layoutKind === "entry" ? "ENTRY" : "HOME", "icon": "home" },
                    { "idx": 1, "lbl": "CAMERAS", "icon": "camera" },
                    { "idx": 2, "lbl": "HOUSE & SYS", "icon": "settings" }
                ]
                delegate: Rectangle {
                    width: 214; height: 68; radius: 16
                    property bool sel: root.activeTab === modelData.idx
                    color: sel ? "#172554" : "transparent"
                    border.width: sel ? 1.5 : 0; border.color: "#38BDF8"
                    Row {
                        anchors.centerIn: parent; spacing: 10
                        VectorIcon { kind: modelData.icon; strokeColor: parent.parent.sel ? "#38BDF8" : "#64748B"; width: 28; height: 28 }
                        Text { text: modelData.lbl; color: parent.parent.sel ? "#F8FAFC" : "#94A3B8"; font.pixelSize: 18; font.bold: true; anchors.verticalCenter: parent.verticalCenter }
                    }
                    MouseArea { anchors.fill: parent; onClicked: { root.wakeScreen(false); root.activeTab = modelData.idx; } }
                }
            }
        }
    }

    // =========================================================================
    // FULLSCREEN CAMERA & AUTO-MOTION POP-UP OVERLAY
    // =========================================================================
    Rectangle {
        anchors.fill: parent; color: "#05080F"; visible: root.fullscreenCamOpen; z: 100

        Rectangle {
            x: 0; y: 0; width: 720; height: 96
            color: root.fullscreenIsMotionAlert ? (root.motionUrgent ? "#7F1D1D" : "#78350F") : "#0F172A"
            Column {
                x: 24; anchors.verticalCenter: parent.verticalCenter
                Text { text: root.fullscreenIsMotionAlert ? root.motionLabel : (root.camTitleFor(root.fullscreenCamSlug) + " · LIVE"); color: "#FFFFFF"; font.pixelSize: 26; font.bold: true }
                Text {
                    text: root.fullscreenIsMotionAlert ? ("LIVE MOTION FEED · Auto-close in " + root.motionRemainingS + "s") : ("LIVE FEED · " + root.clockTime)
                    color: "#E2E8F0"; font.pixelSize: 15; font.bold: true
                }
            }
            Rectangle {
                anchors.right: parent.right; anchors.rightMargin: 20; anchors.verticalCenter: parent.verticalCenter
                width: 132; height: 56; radius: 14; color: "#1E293B"; border.color: "#94A3B8"; border.width: 1.5
                Text { anchors.centerIn: parent; text: "CLOSE"; color: "#FFFFFF"; font.pixelSize: 20; font.bold: true }
                MouseArea {
                    anchors.fill: parent
                    onClicked: {
                        if (root.fullscreenIsMotionAlert) {
                            root.dismissedMotionSeq = root.lastMotionSeq;
                            root.sendAction({ "action": "dismiss_motion" });
                        }
                        root.fullscreenIsMotionAlert = false;
                        root.fullscreenCamOpen = false;
                    }
                }
            }
        }

        Row {
            x: 20; y: 112; spacing: 12
            Repeater {
                model: root.camerasList
                delegate: Rectangle {
                    width: 218; height: 54; radius: 14
                    property bool sel: root.fullscreenCamSlug === modelData.slug
                    color: sel ? "#0284C7" : "#151F32"
                    border.color: sel ? "#7DD3FC" : "#28354D"; border.width: 1.5
                    Text { anchors.centerIn: parent; text: modelData.title.toUpperCase(); color: "#FFFFFF"; font.pixelSize: 17; font.bold: true; elide: Text.ElideRight; width: 200; horizontalAlignment: Text.AlignHCenter }
                    MouseArea { anchors.fill: parent; onClicked: { root.wakeScreen(false); root.fullscreenCamSlug = modelData.slug; } }
                }
            }
        }

        LiveCamBox {
            x: 16; y: 180; width: 688; height: 916; radius: 20
            camSlug: root.fullscreenCamSlug
            tick: root.camFrameTick
            fastMode: true
            fillKind: root.isPortraitCam(root.fullscreenCamSlug) ? Image.PreserveAspectCrop : Image.PreserveAspectFit
        }

        Row {
            x: 20; y: 1116; spacing: 16
            Rectangle {
                width: 332; height: 132; radius: 20; color: root.porchOn ? "#3B270C" : "#152033"; border.color: "#F59E0B"; border.width: 2
                Column {
                    anchors.centerIn: parent; spacing: 4
                    Text { text: "PORCH LIGHTS 100%"; color: "#FDE68A"; font.pixelSize: 22; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                    Text { text: root.porchOn ? "Front & Entry ON" : "Tap to Illuminate"; color: "#CBD5E1"; font.pixelSize: 16; anchors.horizontalCenter: parent.horizontalCenter }
                }
                MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "porch_boost" }) }
            }
            Rectangle {
                visible: root.hasLock
                width: 332; height: 132; radius: 20; color: root.doorLocked ? "#0B261E" : "#3B1218"; border.color: root.doorLocked ? "#10B981" : "#EF4444"; border.width: 2
                Column {
                    anchors.centerIn: parent; spacing: 4
                    Text { text: root.confirmLockToggle ? "TAP AGAIN TO CONFIRM" : (root.doorLocked ? "DOOR: LOCKED" : "DOOR: UNLOCKED"); color: "#FFFFFF"; font.pixelSize: 21; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                    Text { text: "Tap 2x to Toggle"; color: root.doorLocked ? "#6EE7B7" : "#FCA5A5"; font.pixelSize: 16; anchors.horizontalCenter: parent.horizontalCenter }
                }
                MouseArea {
                    anchors.fill: parent
                    onClicked: {
                        if (!root.confirmLockToggle) root.confirmLockToggle = true;
                        else { root.confirmLockToggle = false; root.sendAction({ "action": "toggle_lock" }); }
                    }
                }
            }
        }
    }
}
