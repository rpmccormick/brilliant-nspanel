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
    property string layoutKind: "living"   // "living" (5-pair sliders + scenes) or "entry" (cameras + lock/foyer)
    property bool autoMotionPopup: false

    // 0=Custom Home, 1=Media, 2=Lights/Doors/Shades, 3=Thermostats+Power/Water, 4=System/Assist, 5=Cameras
    property int subPage: 0
    property string displayMode: "interactive"   // "interactive" | "ambient" | "off"
    property bool screenAwake: displayMode !== "off"
    property int panelBrightness: 8
    property int panelBrightPct: 53
    property int panelVolPct: 80
    property bool panelVolMuted: false

    // --- Header & Unified Status Crown State ---
    property string clockTime: "--:--"
    property string clockShort: "--:--"
    property string clockDate: "---"
    property string wxTemp: "--"
    property string wxCond: ""
    property bool wxIsNight: false

    property string crownLeftText: "✓"
    property bool crownLeftAlert: false
    property string crownRightText: "LOCKED"
    property bool crownRightAlert: false
    property bool crownUrgent: false
    property bool hasFrontLock: false
    property bool frontLocked: true
    property bool hasBackLock: false
    property bool backLocked: true
    property bool doorOpen: false
    property bool hasEv: false
    property int evPct: 0
    property bool evLocked: true
    property bool evPlugged: false
    property bool porchOn: false

    // --- 5-Pair Physical / Touch Sliders State ---
    property int sliderPair: 0
    property double pairOptUntil: 0
    property double leftOptUntil: 0
    property double rightOptUntil: 0
    property int leftOptPct: 0
    property int rightOptPct: 0
    property int lastLeftHwSeq: 0
    property int lastRightHwSeq: 0
    property bool sliderPollBusy: false
    property bool statePollBusy: false
    property double statePollSince: 0
    property double leftDragSendMs: 0
    property double rightDragSendMs: 0
    property var sliderPairs: ([
        {
            "idx": 0,
            "is_system": false,
            "left": { "key": "left_0", "name": "LIVING\nROOM", "flat": "LIVING ROOM", "on": false, "pct": 0, "color": "#F59E0B", "is_system": false, "is_cover": false },
            "right": { "key": "right_0", "name": "KITCHEN", "flat": "KITCHEN", "on": false, "pct": 0, "color": "#38BDF8", "is_system": false, "is_cover": false }
        }
    ])

    // --- Scenes, Media, Shades, Thermostats, Utilities, Voice & Tiles ---
    property var scenesList: []
    property var heroLeft: ({ "enabled": false, "title": "TV Backlight", "subtitle_off": "OFF", "on": false, "pct": 0, "presets": [0, 25, 60, 85] })
    property var heroRight: ({ "enabled": false, "title": "Ambient Stage", "subtitle": "OFF", "on": false, "selected_option": "", "options": [] })
    property var mediaInfo: ({ "enabled": false, "on": false, "state": "off", "app": "" })
    property var shadesInfo: ({ "enabled": false, "title": "Window Shades", "pos": 0, "closed_pos": 0, "half_pos": 55, "open_pos": 100, "items": [] })
    property var thermostatsList: []
    property int primaryCurrentTemp: 70
    property int primaryTargetTemp: 70
    property string primaryHvacAction: "idle"
    property var utilInfo: ({ "has_power": false, "tou_tier": "Normal", "power_watts": 0, "ups_pct": 100, "has_water": false, "water_gpm": 0.0, "water_today_gal": 0, "water_leak": false })
    property var voiceInfo: ({ "enabled": true, "transcript": "", "reply": "" })
    property string voiceStatusText: "Tap a quick Assist command below or use push-to-talk on NSPanel Pro."
    property var tilesList: []
    property var houseTilesList: []
    property var camerasList: []

    // --- Camera, Motion Takeover & Ambient Photo Slideshow State ---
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

    property bool photosEnabled: false
    property int photoSlot: -1
    property bool photoShowB: false
    property string photoUrlA: ""
    property string photoUrlB: ""
    property bool overlayAtBottom: false
    property int overlayShiftX: 0

    property bool confirmStockUi: false
    property bool confirmFrontLock: false
    property bool confirmBackLock: false
    property double suppressSyncUntil: 0

    function nowMs() { return Date.now(); }

    onDisplayModeChanged: {
        if (displayMode !== "interactive") {
            resetToHomeAndDefaultSliders(false);
        }
        if (displayMode === "ambient" && photosEnabled && photoUrlA === "" && photoUrlB === "") {
            advanceSlideshowPhoto(Math.floor(Date.now() / 28000));
        }
    }

    function advanceSlideshowPhoto(nextSlot) {
        if (!hubUrl || !photosEnabled || nextSlot < 0) return;
        photoSlot = nextSlot;
        overlayAtBottom = (Math.floor(nextSlot / 2) % 2) === 1;
        overlayShiftX = ((nextSlot % 5) - 2) * 7;
        var nextUrl = hubUrl + "/v1/panel/photo.jpg?panel=" + encodeURIComponent(panelId) + "&slot=" + nextSlot + "&w=720&h=1280";
        if (!photoShowB) {
            photoUrlB = nextUrl;
            photoShowB = true;
        } else {
            photoUrlA = nextUrl;
            photoShowB = false;
        }
    }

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

    function wakeScreen(isAlert) {
        displayMode = "interactive";
        postJson(hwUrl + "/wake", {
            "hold_s": isAlert ? 45 : 42,
            "alert": !!isAlert,
            "kind": isAlert ? "alert" : "touch"
        });
    }

    function resetToHomeAndDefaultSliders(wakeInteractive) {
        subPage = 0;
        if (sliderPair !== 0) {
            sliderPair = 0;
            pairOptUntil = nowMs() + 2600;
            postJson(hwUrl + "/sliders_cfg", { "pair": 0 });
            if (hubUrl) {
                postJson(hubUrl + "/v1/panel/action", { "panel": panelId, "action": "set_slider_pair", "pair": 0 });
            }
        }
        if (wakeInteractive) wakeScreen(false);
    }

    function sendAction(payload) {
        if (!hubUrl) return;
        payload.panel = panelId;
        suppressSyncUntil = nowMs() + 1500;
        wakeScreen(false);
        postJson(hubUrl + "/v1/panel/action", payload, function(res) {
            if (res && res.reply) {
                voiceStatusText = res.reply;
            }
            pollState();
        });
    }

    function currentPairObj() {
        if (!sliderPairs || sliderPairs.length === 0) return null;
        var idx = Math.max(0, Math.min(sliderPairs.length - 1, sliderPair));
        return sliderPairs[idx];
    }

    function effectiveSidePct(side) {
        var pr = currentPairObj();
        if (!pr) return 0;
        var sc = pr[side] || {};
        if (sc.is_system) {
            return side === "left" ? panelBrightPct : (panelVolMuted ? 0 : panelVolPct);
        }
        if (side === "left" && nowMs() < leftOptUntil) return leftOptPct;
        if (side === "right" && nowMs() < rightOptUntil) return rightOptPct;
        return sc.pct || 0;
    }

    function cycleSliderPair(delta) {
        if (!sliderPairs || sliderPairs.length <= 1) return;
        var nextIdx = (sliderPair + delta + sliderPairs.length) % sliderPairs.length;
        sliderPair = nextIdx;
        pairOptUntil = nowMs() + 2600;
        wakeScreen(false);
        postJson(hwUrl + "/sliders_cfg", { "pair": nextIdx });
        if (hubUrl) {
            postJson(hubUrl + "/v1/panel/action", { "panel": panelId, "action": "set_slider_pair", "pair": nextIdx });
        }
    }

    function tapSliderSide(side) {
        var pr = currentPairObj();
        if (!pr) return;
        var sc = pr[side] || {};
        wakeScreen(false);
        if (sc.is_system) {
            var op = side === "left" ? "reset_bright" : "toggle_mute";
            postJson(hwUrl + "/panel_av", { "op": op }, function(res) {
                if (res && res.ok) {
                    panelBrightPct = res.brightness_pct;
                    panelVolPct = res.volume_pct;
                    panelVolMuted = !!res.volume_muted;
                }
            });
            return;
        }
        sendAction({ "action": "toggle_pair_side", "pair": sliderPair, "side": side });
    }

    function dragSliderSide(side, pct, isFinal) {
        var pr = currentPairObj();
        if (!pr) return;
        var sc = pr[side] || {};
        var clamped = Math.max(0, Math.min(100, Math.round(pct)));
        if (side === "left") { leftOptPct = clamped; leftOptUntil = nowMs() + 1400; }
        else { rightOptPct = clamped; rightOptUntil = nowMs() + 1400; }

        var tNow = nowMs();
        if (!isFinal) {
            if (side === "left" && (tNow - leftDragSendMs) < 115) return;
            if (side === "right" && (tNow - rightDragSendMs) < 115) return;
        }
        if (side === "left") leftDragSendMs = tNow;
        else rightDragSendMs = tNow;

        if (sc.is_system) {
            if (side === "left") {
                panelBrightPct = clamped;
                postJson(hwUrl + "/panel_av", { "op": "set_bright_pct", "pct": clamped });
            } else {
                panelVolPct = clamped;
                panelVolMuted = (clamped <= 0);
                postJson(hwUrl + "/panel_av", { "op": "set_vol_pct", "pct": clamped, "commit": !!isFinal });
            }
            return;
        }
        if (hubUrl) {
            postJson(hubUrl + "/v1/panel/action", {
                "panel": panelId,
                "action": "set_pair_side",
                "pair": sliderPair,
                "side": side,
                "pct": clamped,
                "final": !!isFinal
            });
        }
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
                    if (d.display_mode) displayMode = String(d.display_mode);
                    if (d.active_level) panelBrightness = d.active_level;
                    if (typeof d.brightness_pct === "number") panelBrightPct = d.brightness_pct;
                    if (typeof d.volume_pct === "number") panelVolPct = d.volume_pct;
                    if (typeof d.volume_muted === "boolean") panelVolMuted = d.volume_muted;
                    if (typeof d.slider_pair === "number" && nowMs() >= pairOptUntil) sliderPair = d.slider_pair;
                } catch (e) {}
                if (hubUrl && !statePollBusy) pollState();
            }
        };
        xhr.send();
    }

    function pollLocalSliders() {
        if (sliderPollBusy) return;
        sliderPollBusy = true;
        var xhr = new XMLHttpRequest();
        xhr.open("GET", hwUrl + "/sliders");
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            sliderPollBusy = false;
            if (xhr.status !== 200) return;
            try {
                var d = JSON.parse(xhr.responseText);
                if (!d || !d.ok) return;
                if (d.display_mode) displayMode = String(d.display_mode);
                if (typeof d.brightness_pct === "number") panelBrightPct = d.brightness_pct;
                if (typeof d.volume_pct === "number") panelVolPct = d.volume_pct;
                if (typeof d.volume_muted === "boolean") panelVolMuted = d.volume_muted;
                if (typeof d.pair === "number" && nowMs() >= pairOptUntil) sliderPair = d.pair;

                if (d.left && d.left.seq !== lastLeftHwSeq) {
                    lastLeftHwSeq = d.left.seq;
                    if (d.left.sliding || d.left.gesture === "slide_end" || d.left.gesture === "double_tap" || d.left.gesture === "tap_applied") {
                        leftOptPct = d.left.pct;
                        leftOptUntil = nowMs() + 1500;
                    }
                }
                if (d.right && d.right.seq !== lastRightHwSeq) {
                    lastRightHwSeq = d.right.seq;
                    if (d.right.sliding || d.right.gesture === "slide_end" || d.right.gesture === "double_tap" || d.right.gesture === "tap_applied") {
                        rightOptPct = d.right.pct;
                        rightOptUntil = nowMs() + 1500;
                    }
                }
            } catch (e) {}
        };
        xhr.send();
    }

    function pollState() {
        if (!hubUrl) return;
        if (statePollBusy && (nowMs() - statePollSince) < 3500) return;
        statePollBusy = true;
        statePollSince = nowMs();

        var xhr = new XMLHttpRequest();
        xhr.open("GET", hubUrl + "/v1/panel/state?panel=" + encodeURIComponent(panelId));
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            statePollBusy = false;
            if (xhr.status !== 200) return;
            try {
                var d = JSON.parse(xhr.responseText);
                if (!d || !d.ok) return;

                panelBadge = d.badge || panelBadge;
                layoutKind = d.layout || "living";
                autoMotionPopup = !!d.auto_motion_popup;
                clockTime = d.clock_time || clockTime;
                clockShort = d.clock_short || clockTime;
                clockDate = d.clock_date || clockDate;

                if (d.weather) {
                    wxTemp = String(d.weather.temp);
                    wxCond = d.weather.condition || "";
                    wxIsNight = !!d.weather.is_night;
                }
                if (d.crown) {
                    crownLeftText = d.crown.left_text || "✓";
                    crownLeftAlert = !!d.crown.left_alert;
                    crownRightText = d.crown.right_text || "LOCKED";
                    crownRightAlert = !!d.crown.right_alert;
                    crownUrgent = !!d.crown.urgent;
                    hasFrontLock = !!d.crown.has_front_lock;
                    frontLocked = !!d.crown.front_locked;
                    hasBackLock = !!d.crown.has_back_lock;
                    backLocked = !!d.crown.back_locked;
                    doorOpen = !!d.crown.door_open;
                    hasEv = !!d.crown.has_ev;
                    evPct = d.crown.ev_pct || 0;
                    evLocked = !!d.crown.ev_locked;
                    evPlugged = !!d.crown.ev_plugged;
                }
                if (d.thermostats && d.thermostats.length > 0) {
                    thermostatsList = d.thermostats;
                    primaryCurrentTemp = d.thermostats[0].current || 70;
                    primaryTargetTemp = d.thermostats[0].target || 70;
                    primaryHvacAction = d.thermostats[0].action || "idle";
                }
                if (d.utilities) utilInfo = d.utilities;
                if (d.shades) shadesInfo = d.shades;
                if (d.media) mediaInfo = d.media;
                if (d.voice) {
                    voiceInfo = d.voice;
                    if (d.voice.reply) voiceStatusText = d.voice.reply;
                }
                if (d.cameras) {
                    camerasList = d.cameras;
                    if (!homeCamSlug && d.cameras.length > 0) {
                        homeCamSlug = d.default_camera || d.cameras[0].slug;
                    }
                }
                if (d.ambient) {
                    photosEnabled = !!d.ambient.photos_enabled;
                    postJson(hwUrl + "/ambient_sync", {
                        "wash_active": !!d.ambient.wash_active,
                        "wash_age_s": d.ambient.wash_age_s || 0.0
                    });
                }

                if (nowMs() >= suppressSyncUntil) {
                    if (d.slider_pairs && d.slider_pairs.length > 0) sliderPairs = d.slider_pairs;
                    if (typeof d.slider_pair === "number" && nowMs() >= pairOptUntil) sliderPair = d.slider_pair;
                    if (d.scenes) scenesList = d.scenes;
                    if (d.hero_left) heroLeft = d.hero_left;
                    if (d.hero_right) heroRight = d.hero_right;
                    if (d.tiles) tilesList = d.tiles;
                    if (d.house_tiles) houseTilesList = d.house_tiles;
                    if (d.front_door) porchOn = !!d.front_door.porch_on;
                }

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

    Timer {
        id: sliderTimer
        interval: root.displayMode === "interactive" ? 42 : 450
        running: true
        repeat: true
        onTriggered: pollLocalSliders()
    }

    Timer {
        id: pollTimer
        interval: (root.displayMode === "interactive" || root.fullscreenCamOpen) ? 650 : 2400
        running: true
        repeat: true
        onTriggered: pollState()
    }

    Timer {
        id: hwSyncTimer
        interval: 4500
        running: true
        repeat: true
        onTriggered: pollLocalHw()
    }

    Timer {
        id: slideshowTimer
        interval: 28000
        running: root.displayMode === "ambient" && root.photosEnabled
        repeat: true
        onTriggered: root.advanceSlideshowPhoto(Math.floor(Date.now() / 28000))
    }

    Timer {
        id: camRefreshTimer
        interval: root.fullscreenCamOpen ? 300 : 1350
        running: root.screenAwake && (root.fullscreenCamOpen || root.subPage === 5 || (root.layoutKind === "entry" && root.subPage === 0))
        repeat: true
        onTriggered: root.camFrameTick = (root.camFrameTick + 1) % 100000
    }

    Timer {
        interval: 4500
        running: root.confirmStockUi || root.confirmFrontLock || root.confirmBackLock
        repeat: false
        onTriggered: {
            root.confirmStockUi = false;
            root.confirmFrontLock = false;
            root.confirmBackLock = false;
        }
    }

    // =========================================================================
    // VECTOR ICONS (Zero Emoji Font Dependency on Embedded Yocto Linux)
    // =========================================================================
    component VectorIcon: Canvas {
        property string kind: "bulb"
        property color strokeColor: "#F8FAFC"
        width: 32; height: 32
        onKindChanged: requestPaint()
        onStrokeColorChanged: requestPaint()
        onPaint: {
            var ctx = getContext("2d");
            ctx.reset();
            ctx.strokeStyle = strokeColor;
            ctx.fillStyle = strokeColor;
            ctx.lineWidth = 2.5;
            ctx.lineCap = "round";
            ctx.lineJoin = "round";

            if (kind === "home") {
                ctx.beginPath();
                ctx.moveTo(5, 16); ctx.lineTo(16, 6); ctx.lineTo(27, 16);
                ctx.moveTo(9, 14); ctx.lineTo(9, 26); ctx.lineTo(23, 26); ctx.lineTo(23, 14);
                ctx.stroke();
            } else if (kind === "tv") {
                ctx.strokeRect(5, 7, 22, 15);
                ctx.beginPath(); ctx.moveTo(11, 26); ctx.lineTo(21, 26); ctx.moveTo(16, 22); ctx.lineTo(16, 26); ctx.stroke();
            } else if (kind === "bulb") {
                ctx.beginPath();
                ctx.arc(16, 12, 7, Math.PI * 0.82, Math.PI * 0.18, false);
                ctx.lineTo(19, 21); ctx.lineTo(13, 21); ctx.closePath();
                ctx.stroke();
                ctx.beginPath(); ctx.moveTo(13, 25); ctx.lineTo(19, 25); ctx.moveTo(14, 28); ctx.lineTo(18, 28); ctx.stroke();
            } else if (kind === "camera") {
                ctx.strokeRect(4, 8, 24, 17);
                ctx.beginPath(); ctx.arc(16, 16.5, 4.8, 0, Math.PI * 2); ctx.stroke();
                ctx.fillRect(22, 11, 3, 3);
            } else if (kind === "lock") {
                ctx.strokeRect(8, 14, 16, 13);
                ctx.beginPath(); ctx.arc(16, 14, 5, Math.PI, 0, false); ctx.stroke();
            } else if (kind === "unlock") {
                ctx.strokeRect(8, 14, 16, 13);
                ctx.beginPath(); ctx.arc(13, 12, 5, Math.PI, -0.2, false); ctx.stroke();
            } else if (kind === "roof") {
                ctx.beginPath(); ctx.moveTo(3, 18); ctx.lineTo(16, 7); ctx.lineTo(29, 18); ctx.stroke();
                for (var i = 0; i < 5; i++) { ctx.beginPath(); ctx.arc(6 + i * 5, 22, 1.7, 0, Math.PI * 2); ctx.fill(); }
            } else if (kind === "sun") {
                ctx.beginPath(); ctx.arc(16, 16, 5.5, 0, Math.PI * 2); ctx.stroke();
                for (var a = 0; a < 8; a++) {
                    var r = a * Math.PI / 4;
                    ctx.beginPath();
                    ctx.moveTo(16 + Math.cos(r) * 8.8, 16 + Math.sin(r) * 8.8);
                    ctx.lineTo(16 + Math.cos(r) * 12, 16 + Math.sin(r) * 12);
                    ctx.stroke();
                }
            } else if (kind === "moon") {
                ctx.beginPath();
                ctx.arc(17, 16, 8, 0.4, Math.PI * 1.55, false);
                ctx.arc(21, 13, 6.5, Math.PI * 1.45, 0.5, true);
                ctx.stroke();
            } else if (kind === "power") {
                ctx.beginPath(); ctx.moveTo(16, 5); ctx.lineTo(16, 16); ctx.stroke();
                ctx.beginPath(); ctx.arc(16, 17, 8, -Math.PI * 0.32, Math.PI * 1.32, false); ctx.stroke();
            } else if (kind === "mic") {
                ctx.strokeRect(12, 5, 8, 13);
                ctx.beginPath(); ctx.arc(16, 15, 8, 0, Math.PI, false); ctx.moveTo(16, 23); ctx.lineTo(16, 28); ctx.moveTo(11, 28); ctx.lineTo(21, 28); ctx.stroke();
            }
        }
    }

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
            anchors.fill: parent; anchors.margins: 15; spacing: 13
            Rectangle {
                width: 48; height: 48; radius: 13; anchors.verticalCenter: parent.verticalCenter
                color: ltile.activeOn ? ltile.accentColor : "#1E293B"
                VectorIcon { anchors.centerIn: parent; kind: ltile.iconKind; strokeColor: ltile.activeOn ? "#070B12" : "#94A3B8" }
            }
            Column {
                anchors.verticalCenter: parent.verticalCenter; spacing: 2; width: parent.width - 72
                Text { text: ltile.title; color: "#F8FAFC"; font.pixelSize: 21; font.bold: true; elide: Text.ElideRight; width: parent.width }
                Text {
                    text: ltile.subText !== "" ? ltile.subText : (ltile.activeOn ? "ON" : "OFF")
                    color: ltile.activeOn ? ltile.accentColor : "#64748B"
                    font.pixelSize: 15; font.bold: true; elide: Text.ElideRight; width: parent.width
                }
            }
        }
        MouseArea { id: tileMa; anchors.fill: parent; onClicked: ltile.tapped() }
    }

    // =========================================================================
    // TOP UNIFIED STATUS CROWN HEADER (88px)
    // =========================================================================
    Rectangle {
        x: 0; y: 0; width: 720; height: 88; color: "#090E18"
        Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: "#1E293B" }

        // Left: Weather + Outdoor Temp
        Row {
            anchors.left: parent.left; anchors.leftMargin: 20; anchors.verticalCenter: parent.verticalCenter; spacing: 10
            VectorIcon {
                kind: root.wxIsNight ? "moon" : "sun"
                strokeColor: root.wxIsNight ? "#93C5FD" : "#FBBF24"
                width: 28; height: 28; anchors.verticalCenter: parent.verticalCenter
            }
            Column {
                anchors.verticalCenter: parent.verticalCenter
                Text { text: root.wxTemp + "°"; color: "#F8FAFC"; font.pixelSize: 28; font.bold: true }
                Text { text: root.panelBadge; color: "#64748B"; font.pixelSize: 12; font.bold: true }
            }
        }

        // Center: Unified Status Crown Pill ([ Left Wing | Home Orb | Right Wing ])
        Item {
            width: 316; height: 68; anchors.centerIn: parent

            Rectangle {
                width: 312; height: 52; radius: 26; anchors.centerIn: parent
                color: "#232834"
                border.width: 2
                border.color: root.crownUrgent ? "#EF4444" : ((root.crownLeftAlert || root.crownRightAlert) ? "#F59E0B" : "#69778C")

                // Left Wing (✓ / FRONT / BACK / WATER)
                Item {
                    x: 8; y: 0; width: 112; height: parent.height
                    Text {
                        anchors.centerIn: parent
                        text: root.crownLeftText
                        color: root.crownLeftAlert ? "#FBBF24" : "#4ADE80"
                        font.pixelSize: 20; font.bold: true
                    }
                    MouseArea {
                        anchors.fill: parent
                        onClicked: {
                            root.wakeScreen(false);
                            root.subPage = (root.crownLeftText === "WATER") ? 3 : 2;
                        }
                    }
                }

                // Right Wing (EV % or LOCKED)
                Item {
                    anchors.right: parent.right; anchors.rightMargin: 8; y: 0; width: 112; height: parent.height
                    Text {
                        anchors.centerIn: parent
                        text: root.crownRightText
                        color: root.crownRightAlert ? "#FB7185" : "#38BDF8"
                        font.pixelSize: 19; font.bold: true
                    }
                    MouseArea {
                        anchors.fill: parent
                        onClicked: {
                            root.wakeScreen(false);
                            root.subPage = 2;
                        }
                    }
                }
            }

            // Center Home Medallion Orb -> Always returns to Custom Home + resets sliders to Pair 0!
            Rectangle {
                width: 68; height: 68; radius: 34; anchors.centerIn: parent
                color: "#232834"; border.width: 2; border.color: "#69778C"
                Rectangle {
                    width: 54; height: 54; radius: 27; anchors.centerIn: parent
                    color: "#000000"
                    border.width: 2.5
                    border.color: root.subPage === 0 ? "#38BDF8" : "#475569"
                    VectorIcon { anchors.centerIn: parent; kind: "home"; strokeColor: "#F8FAFC"; width: 26; height: 26 }
                }
                MouseArea {
                    anchors.fill: parent
                    onClicked: root.resetToHomeAndDefaultSliders(true)
                }
            }
        }

        // Right: Clock + Date
        Column {
            anchors.right: parent.right; anchors.rightMargin: 20; anchors.verticalCenter: parent.verticalCenter
            Text { text: root.clockShort; color: "#F8FAFC"; font.pixelSize: 28; font.bold: true; anchors.right: parent.right }
            Text { text: root.clockDate; color: "#94A3B8"; font.pixelSize: 13; font.bold: true; anchors.right: parent.right }
        }
    }

    // =========================================================================
    // SUBPAGE 0 (LIVING / SLIDER DECK HOME): 5-PAIR CAPSULE SLIDERS + SCENES + TILES
    // =========================================================================
    Item {
        x: 20; y: 102; width: 680; height: 1054
        visible: root.subPage === 0 && root.layoutKind !== "entry"

        // Row 1: 5-Pair < | Left Box | Dual Vertical Capsule Sliders + Dots | Right Box | >
        Rectangle {
            x: 0; y: 0; width: 680; height: 220; radius: 22; color: "#0F1726"; border.color: "#1E293B"; border.width: 1.5

            property var curPair: root.currentPairObj()
            property var leftSpec: curPair ? curPair.left : ({ "name": "LEFT", "color": "#F59E0B" })
            property var rightSpec: curPair ? curPair.right : ({ "name": "RIGHT", "color": "#38BDF8" })
            property int lPct: root.effectiveSidePct("left")
            property int rPct: root.effectiveSidePct("right")

            // Left "<" Pair Switcher
            Rectangle {
                x: 10; y: 16; width: 48; height: 188; radius: 14
                color: prevMa.pressed ? "#1E293B" : "transparent"
                Text { anchors.centerIn: parent; text: "‹"; color: "#94A3B8"; font.pixelSize: 44; font.bold: true }
                MouseArea { id: prevMa; anchors.fill: parent; onClicked: root.cycleSliderPair(-1) }
            }

            // Left Side Status / Toggle Box
            Rectangle {
                x: 64; y: 16; width: 176; height: 188; radius: 18
                property color acc: parent.leftSpec.color || "#F59E0B"
                color: parent.lPct > 0 ? Qt.rgba(acc.r, acc.g, acc.b, 0.15) : "#141E30"
                border.width: parent.lPct > 0 ? 2 : 1
                border.color: parent.lPct > 0 ? acc : "#1E293B"

                Column {
                    anchors.centerIn: parent; spacing: 8; width: parent.width - 12
                    Text {
                        text: parent.parent.parent.leftSpec.name || "LEFT"
                        color: "#F8FAFC"; font.pixelSize: 22; font.bold: true
                        horizontalAlignment: Text.AlignHCenter; width: parent.width
                    }
                    Text {
                        text: parent.parent.parent.lPct > 0 ? (parent.parent.parent.lPct + "%") : "OFF"
                        color: parent.parent.parent.lPct > 0 ? parent.parent.acc : "#64748B"
                        font.pixelSize: 26; font.bold: true
                        horizontalAlignment: Text.AlignHCenter; width: parent.width
                    }
                }
                MouseArea { anchors.fill: parent; onClicked: root.tapSliderSide("left") }
            }

            // Center Dual Vertical Capsule Sliders + 5 Pair Dots
            Item {
                x: 250; y: 12; width: 180; height: 196

                Row {
                    anchors.top: parent.top; anchors.topMargin: 4; anchors.horizontalCenter: parent.horizontalCenter; spacing: 22

                    // Left Vertical Capsule
                    Rectangle {
                        id: vPillLeft
                        width: 58; height: 158; radius: 29; color: "#1A2438"; border.color: "#334155"; border.width: 2; clip: true
                        Rectangle {
                            anchors.left: parent.left; anchors.right: parent.right; anchors.bottom: parent.bottom
                            height: Math.round(parent.height * root.effectiveSidePct("left") / 100.0)
                            color: (root.currentPairObj() && root.currentPairObj().left.color) ? root.currentPairObj().left.color : "#F59E0B"
                            Behavior on height { NumberAnimation { duration: 65 } }
                        }
                        MouseArea {
                            anchors.fill: parent
                            onPressed: {
                                root.wakeScreen(false);
                                var p = 100 - Math.round((mouse.y / vPillLeft.height) * 100);
                                root.dragSliderSide("left", p, false);
                            }
                            onPositionChanged: {
                                if (!pressed) return;
                                var p = 100 - Math.round((mouse.y / vPillLeft.height) * 100);
                                root.dragSliderSide("left", p, false);
                            }
                            onReleased: {
                                var p = 100 - Math.round((mouse.y / vPillLeft.height) * 100);
                                root.dragSliderSide("left", p, true);
                            }
                        }
                    }

                    // Right Vertical Capsule
                    Rectangle {
                        id: vPillRight
                        width: 58; height: 158; radius: 29; color: "#1A2438"; border.color: "#334155"; border.width: 2; clip: true
                        Rectangle {
                            anchors.left: parent.left; anchors.right: parent.right; anchors.bottom: parent.bottom
                            height: Math.round(parent.height * root.effectiveSidePct("right") / 100.0)
                            color: (root.currentPairObj() && root.currentPairObj().right.color) ? root.currentPairObj().right.color : "#38BDF8"
                            Behavior on height { NumberAnimation { duration: 65 } }
                        }
                        MouseArea {
                            anchors.fill: parent
                            onPressed: {
                                root.wakeScreen(false);
                                var p = 100 - Math.round((mouse.y / vPillRight.height) * 100);
                                root.dragSliderSide("right", p, false);
                            }
                            onPositionChanged: {
                                if (!pressed) return;
                                var p = 100 - Math.round((mouse.y / vPillRight.height) * 100);
                                root.dragSliderSide("right", p, false);
                            }
                            onReleased: {
                                var p = 100 - Math.round((mouse.y / vPillRight.height) * 100);
                                root.dragSliderSide("right", p, true);
                            }
                        }
                    }
                }

                // Pair Indicator Dots
                Row {
                    anchors.bottom: parent.bottom; anchors.horizontalCenter: parent.horizontalCenter; spacing: 8
                    Repeater {
                        model: root.sliderPairs.length
                        delegate: Rectangle {
                            width: index === root.sliderPair ? 20 : 9
                            height: 9; radius: 4.5
                            color: index === root.sliderPair ? "#38BDF8" : "#334155"
                        }
                    }
                }
            }

            // Right Side Status / Toggle Box
            Rectangle {
                x: 440; y: 16; width: 176; height: 188; radius: 18
                property color acc: parent.rightSpec.color || "#38BDF8"
                color: parent.rPct > 0 ? Qt.rgba(acc.r, acc.g, acc.b, 0.15) : "#141E30"
                border.width: parent.rPct > 0 ? 2 : 1
                border.color: parent.rPct > 0 ? acc : "#1E293B"

                Column {
                    anchors.centerIn: parent; spacing: 8; width: parent.width - 12
                    Text {
                        text: parent.parent.parent.rightSpec.name || "RIGHT"
                        color: "#F8FAFC"; font.pixelSize: 22; font.bold: true
                        horizontalAlignment: Text.AlignHCenter; width: parent.width
                    }
                    Text {
                        text: (parent.parent.parent.rightSpec.is_system && root.panelVolMuted)
                              ? "MUTED"
                              : (parent.parent.parent.rPct > 0 ? (parent.parent.parent.rPct + "%") : "OFF")
                        color: parent.parent.parent.rPct > 0 ? parent.parent.acc : "#64748B"
                        font.pixelSize: 26; font.bold: true
                        horizontalAlignment: Text.AlignHCenter; width: parent.width
                    }
                }
                MouseArea { anchors.fill: parent; onClicked: root.tapSliderSide("right") }
            }

            // Right ">" Pair Switcher
            Rectangle {
                x: 622; y: 16; width: 48; height: 188; radius: 14
                color: nextMa.pressed ? "#1E293B" : "transparent"
                Text { anchors.centerIn: parent; text: "›"; color: "#94A3B8"; font.pixelSize: 44; font.bold: true }
                MouseArea { id: nextMa; anchors.fill: parent; onClicked: root.cycleSliderPair(1) }
            }
        }

        // Row 2: 3-Button Quick Scene Strip
        Row {
            x: 0; y: 234; width: 680; height: 78; spacing: 13
            Repeater {
                model: root.scenesList.length > 0 ? root.scenesList : [
                    { "id": "reading_bright", "label": "Bright", "accent": "#38BDF8" },
                    { "id": "warm_relax", "label": "Warm", "accent": "#F59E0B" },
                    { "id": "room_off", "label": "Room Off", "accent": "#F43F5E" }
                ]
                delegate: Rectangle {
                    width: 218; height: 78; radius: 18
                    property color acc: modelData.accent || "#38BDF8"
                    color: Qt.rgba(acc.r, acc.g, acc.b, 0.14)
                    border.color: acc; border.width: 1.5
                    Text { anchors.centerIn: parent; text: modelData.label; color: "#F8FAFC"; font.pixelSize: 21; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "run_scene", "scene_id": modelData.id }) }
                }
            }
        }

        // Row 3: Dual Hero Media / Ambient Stage Cards
        Row {
            x: 0; y: 326; width: 680; height: 204; spacing: 16

            Rectangle {
                width: 332; height: 204; radius: 20
                color: root.heroLeft.on ? "#1E1235" : "#111827"
                border.width: root.heroLeft.on ? 2 : 1.5
                border.color: root.heroLeft.on ? "#A855F7" : "#1E293B"

                Column {
                    x: 18; y: 16; spacing: 4; width: 296
                    Text { text: root.heroLeft.title || "TV Backlight"; color: "#F8FAFC"; font.pixelSize: 23; font.bold: true }
                    Text {
                        text: root.heroLeft.on ? (root.heroLeft.pct + "% · Active") : (root.heroLeft.subtitle_off || "OFF")
                        color: root.heroLeft.on ? "#D8B4FE" : "#64748B"; font.pixelSize: 16; font.bold: true
                    }
                }
                MouseArea {
                    x: 0; y: 0; width: parent.width; height: 132
                    onClicked: root.sendAction({ "action": "set_hero_left", "pct": root.heroLeft.on ? 0 : 25 })
                }

                Row {
                    x: 14; y: 140; spacing: 8
                    Repeater {
                        model: root.heroLeft.presets || [0, 25, 60, 85]
                        delegate: Rectangle {
                            width: 70; height: 48; radius: 12
                            property bool sel: (modelData === 0 && !root.heroLeft.on) || (root.heroLeft.on && Math.abs((root.heroLeft.pct || 0) - modelData) <= 10 && modelData > 0)
                            color: sel ? "#A855F7" : "#1B2436"
                            Text { anchors.centerIn: parent; text: modelData === 0 ? "OFF" : (modelData + "%"); color: "#FFFFFF"; font.pixelSize: 16; font.bold: true }
                            MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_hero_left", "pct": modelData }) }
                        }
                    }
                }
            }

            Rectangle {
                width: 332; height: 204; radius: 20
                color: root.heroRight.on ? "#0C2938" : "#111827"
                border.width: root.heroRight.on ? 2 : 1.5
                border.color: root.heroRight.on ? "#38BDF8" : "#1E293B"

                Column {
                    x: 18; y: 16; spacing: 4; width: 296
                    Text { text: root.heroRight.title || "Ambient Stage"; color: "#F8FAFC"; font.pixelSize: 23; font.bold: true; elide: Text.ElideRight; width: parent.width }
                    Text { text: root.heroRight.subtitle || "OFF"; color: root.heroRight.on ? "#7DD3FC" : "#64748B"; font.pixelSize: 16; font.bold: true; elide: Text.ElideRight; width: parent.width }
                }
                MouseArea {
                    x: 0; y: 0; width: parent.width; height: 132
                    onClicked: root.sendAction({ "action": "toggle_hero_right" })
                }

                Row {
                    x: 14; y: 140; spacing: 8
                    Repeater {
                        model: root.heroRight.options || []
                        delegate: Rectangle {
                            width: 148; height: 48; radius: 12
                            property bool sel: root.heroRight.selected_option === modelData.option
                            color: sel ? "#0284C7" : "#1B2436"
                            Text { anchors.centerIn: parent; text: modelData.label; color: parent.sel ? "#FFFFFF" : "#94A3B8"; font.pixelSize: 15; font.bold: true }
                            MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_hero_right_option", "option": modelData.option }) }
                        }
                    }
                }
            }
        }

        // Row 4: 2x3 Room Light Tiles Grid
        Grid {
            x: 0; y: 546; columns: 2; rowSpacing: 13; columnSpacing: 16
            Repeater {
                model: root.tilesList
                delegate: LightTile {
                    width: 332; height: 112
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
    // SUBPAGE 0 (FRONT ENTRY SECURITY HOME): LIVE CAMERAS + LOCK/PORCH + FOYER
    // =========================================================================
    Item {
        x: 20; y: 102; width: 680; height: 1054
        visible: root.subPage === 0 && root.layoutKind === "entry"

        Rectangle {
            x: 0; y: 0; width: 680; height: 468; radius: 22; color: "#0E1524"; border.color: "#1E293B"; border.width: 1.5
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
                x: 14; y: 68; width: 652; height: 386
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
            x: 0; y: 484; width: 680; height: 128; spacing: 16
            Rectangle {
                width: 332; height: 128; radius: 20
                color: root.frontLocked ? "#0B261E" : "#321216"
                border.width: 2; border.color: root.frontLocked ? "#10B981" : "#EF4444"
                Row {
                    anchors.fill: parent; anchors.margins: 18; spacing: 14
                    Rectangle {
                        width: 56; height: 56; radius: 16; anchors.verticalCenter: parent.verticalCenter
                        color: root.frontLocked ? "#10B981" : "#EF4444"
                        VectorIcon { anchors.centerIn: parent; kind: root.frontLocked ? "lock" : "unlock"; strokeColor: "#070B12" }
                    }
                    Column {
                        anchors.verticalCenter: parent.verticalCenter; spacing: 4
                        Text { text: root.confirmFrontLock ? "TAP AGAIN TO CONFIRM" : (root.frontLocked ? "DOOR LOCKED" : "DOOR UNLOCKED"); color: "#F8FAFC"; font.pixelSize: 20; font.bold: true }
                        Text { text: root.doorOpen ? "Door Open" : "Door Closed · Tap 2x"; color: root.frontLocked ? "#6EE7B7" : "#FCA5A5"; font.pixelSize: 15; font.bold: true }
                    }
                }
                MouseArea {
                    anchors.fill: parent
                    onClicked: {
                        if (!root.confirmFrontLock) root.confirmFrontLock = true;
                        else { root.confirmFrontLock = false; root.sendAction({ "action": "toggle_lock", "which": "front" }); }
                    }
                }
            }

            Rectangle {
                width: 332; height: 128; radius: 20
                color: root.porchOn ? "#2B200D" : "#111827"
                border.width: root.porchOn ? 2 : 1.5; border.color: root.porchOn ? "#F59E0B" : "#1E293B"
                Row {
                    anchors.fill: parent; anchors.margins: 18; spacing: 14
                    Rectangle {
                        width: 56; height: 56; radius: 16; anchors.verticalCenter: parent.verticalCenter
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
            x: 0; y: 628; columns: 2; rowSpacing: 13; columnSpacing: 16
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
    // SUBPAGE 1: MEDIA & AMBIENT STAGE
    // =========================================================================
    Column {
        x: 20; y: 104; width: 680; spacing: 16
        visible: root.subPage === 1

        Rectangle {
            width: 680; height: 168; radius: 22; color: "#111827"; border.color: root.mediaInfo.on ? "#38BDF8" : "#1E293B"; border.width: 1.5
            Column {
                x: 24; anchors.verticalCenter: parent.verticalCenter; spacing: 6; width: 410
                Text { text: "Living Room Media"; color: "#F8FAFC"; font.pixelSize: 26; font.bold: true }
                Text {
                    text: root.mediaInfo.on ? ("Playing · " + (root.mediaInfo.app || root.mediaInfo.state)) : "TV Standby / Off"
                    color: root.mediaInfo.on ? "#7DD3FC" : "#94A3B8"; font.pixelSize: 18; font.bold: true
                }
            }
            Row {
                anchors.right: parent.right; anchors.rightMargin: 22; anchors.verticalCenter: parent.verticalCenter; spacing: 12
                Rectangle {
                    width: 118; height: 66; radius: 16; color: "#0284C7"
                    Text { anchors.centerIn: parent; text: root.mediaInfo.on ? "PLAY/PAUSE" : "TV ON"; color: "#FFFFFF"; font.pixelSize: 16; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "toggle_media" }) }
                }
                Rectangle {
                    width: 118; height: 66; radius: 16; color: "#2C1218"; border.color: "#F43F5E"
                    Text { anchors.centerIn: parent; text: "MEDIA OFF"; color: "#FECDD3"; font.pixelSize: 16; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "media_off" }) }
                }
            }
        }

        Rectangle {
            width: 680; height: 168; radius: 22; color: "#111827"; border.color: root.heroLeft.on ? "#A855F7" : "#1E293B"; border.width: 1.5
            Text { x: 24; y: 20; text: (root.heroLeft.title || "TV Backlight") + " Presets"; color: "#F8FAFC"; font.pixelSize: 23; font.bold: true }
            Row {
                x: 24; y: 78; spacing: 14
                Repeater {
                    model: root.heroLeft.presets || [0, 25, 60, 85]
                    delegate: Rectangle {
                        width: 146; height: 64; radius: 16
                        property bool sel: (modelData === 0 && !root.heroLeft.on) || (root.heroLeft.on && Math.abs((root.heroLeft.pct || 0) - modelData) <= 10 && modelData > 0)
                        color: sel ? "#A855F7" : "#1E293B"
                        Text { anchors.centerIn: parent; text: modelData === 0 ? "OFF" : (modelData + "%"); color: "#FFFFFF"; font.pixelSize: 20; font.bold: true }
                        MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_hero_left", "pct": modelData }) }
                    }
                }
            }
        }
    }

    // =========================================================================
    // SUBPAGE 2: LIGHTS, DOOR LOCKS, EV & MOTORIZED SHADES
    // =========================================================================
    Column {
        x: 20; y: 102; width: 680; spacing: 14
        visible: root.subPage === 2

        // Security & Vehicle Strip
        Rectangle {
            width: 680; height: 132; radius: 20; color: "#111827"; border.color: "#1E293B"; border.width: 1.5
            Row {
                anchors.centerIn: parent; spacing: 12
                Rectangle {
                    width: 208; height: 96; radius: 16
                    color: root.frontLocked ? "#0B261E" : "#321216"
                    border.color: root.frontLocked ? "#10B981" : "#EF4444"; border.width: 1.5
                    Column {
                        anchors.centerIn: parent; spacing: 4
                        Text { text: root.confirmFrontLock ? "TAP 2X CONFIRM" : (root.frontLocked ? "FRONT LOCKED" : "FRONT UNLOCKED"); color: "#F8FAFC"; font.pixelSize: 18; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                        Text { text: root.doorOpen ? "Door Open" : "Tap 2x to Toggle"; color: "#94A3B8"; font.pixelSize: 14; anchors.horizontalCenter: parent.horizontalCenter }
                    }
                    MouseArea {
                        anchors.fill: parent
                        onClicked: {
                            if (!root.confirmFrontLock) root.confirmFrontLock = true;
                            else { root.confirmFrontLock = false; root.sendAction({ "action": "toggle_lock", "which": "front" }); }
                        }
                    }
                }

                Rectangle {
                    width: 208; height: 96; radius: 16
                    color: root.backLocked ? "#0B261E" : "#321216"
                    border.color: root.backLocked ? "#10B981" : "#EF4444"; border.width: 1.5
                    Column {
                        anchors.centerIn: parent; spacing: 4
                        Text { text: root.confirmBackLock ? "TAP 2X CONFIRM" : (root.backLocked ? "BACK LOCKED" : "BACK UNLOCKED"); color: "#F8FAFC"; font.pixelSize: 18; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                        Text { text: root.hasBackLock ? "Tap 2x to Toggle" : "Lock All Doors"; color: "#94A3B8"; font.pixelSize: 14; anchors.horizontalCenter: parent.horizontalCenter }
                    }
                    MouseArea {
                        anchors.fill: parent
                        onClicked: {
                            if (!root.hasBackLock) { root.sendAction({ "action": "lock_all_doors" }); return; }
                            if (!root.confirmBackLock) root.confirmBackLock = true;
                            else { root.confirmBackLock = false; root.sendAction({ "action": "toggle_lock", "which": "back" }); }
                        }
                    }
                }

                Rectangle {
                    width: 208; height: 96; radius: 16
                    color: root.hasEv ? (root.evLocked ? "#0C2938" : "#321216") : "#1A2438"
                    border.color: root.hasEv ? (root.evLocked ? "#38BDF8" : "#EF4444") : "#334155"; border.width: 1.5
                    Column {
                        anchors.centerIn: parent; spacing: 4
                        Text { text: root.hasEv ? ("VEHICLE · " + root.evPct + "%") : "LOCK ALL DOORS"; color: "#F8FAFC"; font.pixelSize: 18; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                        Text { text: root.hasEv ? (root.evLocked ? "Locked" : "Tap to Lock") : "1-Tap Secure"; color: "#7DD3FC"; font.pixelSize: 14; anchors.horizontalCenter: parent.horizontalCenter }
                    }
                    MouseArea {
                        anchors.fill: parent
                        onClicked: root.sendAction({ "action": root.hasEv ? "lock_ev" : "lock_all_doors" })
                    }
                }
            }
        }

        // Motorized Window Shades Card
        Rectangle {
            visible: !!root.shadesInfo.enabled
            width: 680; height: 132; radius: 20; color: "#111827"; border.color: "#1E293B"; border.width: 1.5
            Text { x: 22; y: 14; text: (root.shadesInfo.title || "Window Shades") + " · " + (root.shadesInfo.pos || 0) + "%"; color: "#F8FAFC"; font.pixelSize: 21; font.bold: true }
            Row {
                x: 22; y: 58; spacing: 14
                Rectangle {
                    width: 202; height: 54; radius: 14; color: "#1E293B"
                    Text { anchors.centerIn: parent; text: "CLOSE"; color: "#F8FAFC"; font.pixelSize: 18; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_shade_position", "position": root.shadesInfo.closed_pos || 0 }) }
                }
                Rectangle {
                    width: 202; height: 54; radius: 14; color: "#2E1065"; border.color: "#A855F7"
                    Text { anchors.centerIn: parent; text: "HALF OPEN"; color: "#F3E8FF"; font.pixelSize: 18; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_shade_position", "position": root.shadesInfo.half_pos || 55 }) }
                }
                Rectangle {
                    width: 202; height: 54; radius: 14; color: "#0C2938"; border.color: "#38BDF8"
                    Text { anchors.centerIn: parent; text: "FULL OPEN"; color: "#E0F2FE"; font.pixelSize: 18; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "set_shade_position", "position": root.shadesInfo.open_pos || 100 }) }
                }
            }
        }

        Grid {
            columns: 2; rowSpacing: 13; columnSpacing: 16
            Repeater {
                model: root.tilesList.concat(root.houseTilesList)
                delegate: LightTile {
                    width: 332; height: 108
                    title: modelData.title
                    activeOn: !!modelData.on
                    accentColor: modelData.accent || "#F59E0B"
                    iconKind: modelData.icon || "bulb"
                    onTapped: root.sendAction({ "action": "toggle_entity", "entity_id": modelData.entity_id })
                }
            }
            LightTile {
                width: 332; height: 108
                title: "All Main Lights Off"
                subText: "Tap to Turn Off"
                activeOn: false
                accentColor: "#F43F5E"
                iconKind: "power"
                onTapped: root.sendAction({ "action": "all_off" })
            }
        }
    }

    // =========================================================================
    // SUBPAGE 3: DUAL CIRCULAR THERMOSTATS + TOU POWER & WATER GAUGES
    // =========================================================================
    Column {
        x: 20; y: 102; width: 680; spacing: 16
        visible: root.subPage === 3

        Repeater {
            model: root.thermostatsList
            delegate: Rectangle {
                id: tCard
                property var tObj: modelData
                width: 680; height: 340; radius: 24; color: "#111827"; border.color: "#1E293B"; border.width: 1.5
                property bool isHeating: tObj.action === "heating"
                property bool isCooling: tObj.action === "cooling"

                Text {
                    x: 24; y: 18
                    text: modelData.title + (modelData.humidity > 0 ? (" · " + modelData.humidity + "% RH") : "")
                    color: "#F8FAFC"; font.pixelSize: 23; font.bold: true
                }
                Text {
                    anchors.right: parent.right; anchors.rightMargin: 24; y: 20
                    text: "Floor >= " + modelData.min_temp + "°"
                    color: "#64748B"; font.pixelSize: 16; font.bold: true
                }

                Row {
                    anchors.horizontalCenter: parent.horizontalCenter; y: 66; spacing: 36

                    Rectangle {
                        width: 98; height: 98; radius: 24; color: "#1E293B"; anchors.verticalCenter: parent.verticalCenter
                        Text { anchors.centerIn: parent; text: "−"; color: "#F8FAFC"; font.pixelSize: 48; font.bold: true }
                        MouseArea {
                            anchors.fill: parent
                            onClicked: root.sendAction({
                                "action": "set_climate_temp",
                                "thermostat_id": modelData.id,
                                "temperature": Math.max(modelData.min_temp, modelData.target - 1)
                            })
                        }
                    }

                    // Circular Dial
                    Rectangle {
                        width: 184; height: 184; radius: 92
                        color: parent.parent.isHeating ? "#2A120A" : (parent.parent.isCooling ? "#0A2036" : "#0E1626")
                        border.width: 5
                        border.color: parent.parent.isHeating ? "#F97316" : (parent.parent.isCooling ? "#38BDF8" : "#334155")
                        Column {
                            anchors.centerIn: parent; spacing: 2
                            Text {
                                visible: modelData.target !== modelData.current || parent.parent.parent.isHeating || parent.parent.parent.isCooling
                                text: "SET " + modelData.target + "°"
                                color: parent.parent.parent.isHeating ? "#FDBA74" : "#7DD3FC"
                                font.pixelSize: 18; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter
                            }
                            Text {
                                text: modelData.current + "°"
                                color: "#F8FAFC"; font.pixelSize: 58; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter
                            }
                            Text {
                                text: String(modelData.action || "idle").toUpperCase()
                                color: "#94A3B8"; font.pixelSize: 15; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter
                            }
                        }
                    }

                    Rectangle {
                        width: 98; height: 98; radius: 24; color: "#1E293B"; anchors.verticalCenter: parent.verticalCenter
                        Text { anchors.centerIn: parent; text: "+"; color: "#F8FAFC"; font.pixelSize: 48; font.bold: true }
                        MouseArea {
                            anchors.fill: parent
                            onClicked: root.sendAction({
                                "action": "set_climate_temp",
                                "thermostat_id": modelData.id,
                                "temperature": Math.min(modelData.max_temp, modelData.target + 1)
                            })
                        }
                    }
                }

                Row {
                    anchors.horizontalCenter: parent.horizontalCenter; y: 268; spacing: 14
                    Repeater {
                        model: ["heat", "cool", "heat_cool"]
                        delegate: Rectangle {
                            width: 136; height: 48; radius: 14
                            property bool sel: tCard.tObj.mode === modelData || (modelData === "heat_cool" && tCard.tObj.mode === "auto")
                            color: sel ? "#0284C7" : "#1B2436"; border.color: sel ? "#7DD3FC" : "#334155"
                            Text {
                                anchors.centerIn: parent
                                text: modelData === "heat_cool" ? "AUTO" : modelData.toUpperCase()
                                color: "#F8FAFC"; font.pixelSize: 17; font.bold: true
                            }
                            MouseArea {
                                anchors.fill: parent
                                onClicked: root.sendAction({ "action": "set_climate_mode", "thermostat_id": tCard.tObj.id, "mode": modelData })
                            }
                        }
                    }
                }
            }
        }

        // Utilities Row (TOU Power + Whole-House Water)
        Row {
            visible: root.utilInfo.has_power || root.utilInfo.has_water
            width: 680; height: 148; spacing: 16
            Rectangle {
                width: 332; height: 148; radius: 20; color: "#111827"; border.color: "#1E293B"; border.width: 1.5
                Column {
                    x: 20; anchors.verticalCenter: parent.verticalCenter; spacing: 6
                    Text { text: "POWER & UPS"; color: "#94A3B8"; font.pixelSize: 15; font.bold: true }
                    Text { text: root.utilInfo.power_watts + " W · " + root.utilInfo.tou_tier; color: "#38BDF8"; font.pixelSize: 24; font.bold: true }
                    Text { text: "UPS Battery: " + root.utilInfo.ups_pct + "%"; color: "#E2E8F0"; font.pixelSize: 17; font.bold: true }
                }
            }
            Rectangle {
                width: 332; height: 148; radius: 20; color: "#111827"
                border.color: root.utilInfo.water_leak ? "#EF4444" : "#1E293B"; border.width: 1.5
                Column {
                    x: 20; anchors.verticalCenter: parent.verticalCenter; spacing: 6
                    Text { text: "WHOLE-HOUSE WATER"; color: "#94A3B8"; font.pixelSize: 15; font.bold: true }
                    Text { text: root.utilInfo.water_gpm + " GPM"; color: root.utilInfo.water_leak ? "#EF4444" : "#4ADE80"; font.pixelSize: 24; font.bold: true }
                    Text { text: "Today: " + root.utilInfo.water_today_gal + " gal"; color: "#E2E8F0"; font.pixelSize: 17; font.bold: true }
                }
            }
        }
    }

    // =========================================================================
    // SUBPAGE 4: VOICE ASSIST, HARDWARE BRIGHTNESS/VOLUME & 2-TAP STOCK ROLLBACK
    // =========================================================================
    Column {
        x: 20; y: 104; width: 680; spacing: 16
        visible: root.subPage === 4

        Rectangle {
            width: 680; height: 224; radius: 22; color: "#111827"; border.color: "#1E293B"; border.width: 1.5
            Text { x: 22; y: 16; text: "Home Assistant Assist"; color: "#F8FAFC"; font.pixelSize: 23; font.bold: true }
            Text {
                x: 22; y: 54; width: 636
                text: root.voiceStatusText
                color: "#7DD3FC"; font.pixelSize: 18; wrapMode: Text.WordWrap
            }
            Row {
                x: 22; y: 148; spacing: 12
                Repeater {
                    model: [
                        { "lbl": "House Status", "cmd": "What doors or lights are currently on?" },
                        { "lbl": "Lock Doors", "cmd": "Lock all doors" },
                        { "lbl": "Evening Lights", "cmd": "Set living room lights to 50 percent" }
                    ]
                    delegate: Rectangle {
                        width: 204; height: 56; radius: 14; color: "#1E293B"; border.color: "#38BDF8"
                        Text { anchors.centerIn: parent; text: modelData.lbl; color: "#F8FAFC"; font.pixelSize: 17; font.bold: true }
                        MouseArea { anchors.fill: parent; onClicked: root.sendAction({ "action": "voice_text", "text": modelData.cmd }) }
                    }
                }
            }
        }

        Rectangle {
            width: 680; height: 132; radius: 20; color: "#111827"; border.color: "#1E293B"
            Text { x: 22; y: 14; text: "Hardware PWM Screen Brightness (" + root.panelBrightPct + "%)"; color: "#F8FAFC"; font.pixelSize: 21; font.bold: true }
            Row {
                x: 22; y: 60; spacing: 12
                Repeater {
                    model: [
                        { "lbl": "Sleep", "lvl": 0 },
                        { "lbl": "25%", "lvl": 4 },
                        { "lbl": "53%", "lvl": 8 },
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
                                else {
                                    root.panelBrightness = modelData.lvl;
                                    root.postJson(root.hwUrl + "/brightness", { "level": modelData.lvl });
                                }
                            }
                        }
                    }
                }
            }
        }

        Rectangle {
            width: 680; height: 132; radius: 20; color: "#111827"; border.color: "#1E293B"
            Text { x: 22; y: 14; text: "Panel Speaker Volume (" + (root.panelVolMuted ? "MUTED" : (root.panelVolPct + "%")) + ")"; color: "#F8FAFC"; font.pixelSize: 21; font.bold: true }
            Row {
                x: 22; y: 60; spacing: 12
                Repeater {
                    model: [
                        { "lbl": root.panelVolMuted ? "Unmute" : "Mute", "op": "toggle_mute", "pct": 0 },
                        { "lbl": "25%", "op": "set_vol_pct", "pct": 25 },
                        { "lbl": "50%", "op": "set_vol_pct", "pct": 50 },
                        { "lbl": "80%", "op": "set_vol_pct", "pct": 80 }
                    ]
                    delegate: Rectangle {
                        width: 150; height: 52; radius: 12; color: "#1E293B"
                        Text { anchors.centerIn: parent; text: modelData.lbl; color: "#E2E8F0"; font.pixelSize: 18; font.bold: true }
                        MouseArea {
                            anchors.fill: parent
                            onClicked: {
                                root.wakeScreen(false);
                                root.postJson(root.hwUrl + "/panel_av", { "op": modelData.op, "pct": modelData.pct, "commit": true });
                            }
                        }
                    }
                }
            }
        }

        Rectangle {
            width: 680; height: 86; radius: 18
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
    // SUBPAGE 5: ALL CAMERAS STACK
    // =========================================================================
    Column {
        x: 20; y: 102; width: 680; spacing: 14
        visible: root.subPage === 5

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
    // V2 5-SLOT BOTTOM DOCK WITH CENTER CIRCULAR THERMOSTAT DIAL (108px)
    // =========================================================================
    Rectangle {
        x: 0; y: 1172; width: 720; height: 108; color: "#090E18"
        Rectangle { anchors.top: parent.top; width: parent.width; height: 1.5; color: "#1E293B" }

        Row {
            anchors.centerIn: parent; spacing: 10

            // 1. MEDIA
            Rectangle {
                width: 124; height: 84; radius: 18
                color: root.subPage === 1 ? "#172554" : "transparent"
                border.width: root.subPage === 1 ? 1.5 : 0; border.color: "#38BDF8"
                Column {
                    anchors.centerIn: parent; spacing: 4
                    VectorIcon { kind: "tv"; strokeColor: root.subPage === 1 ? "#38BDF8" : "#94A3B8"; anchors.horizontalCenter: parent.horizontalCenter }
                    Text { text: "MEDIA"; color: root.subPage === 1 ? "#F8FAFC" : "#94A3B8"; font.pixelSize: 14; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                }
                MouseArea { anchors.fill: parent; onClicked: { root.wakeScreen(false); root.subPage = 1; } }
            }

            // 2. LIGHTS & SHADES
            Rectangle {
                width: 124; height: 84; radius: 18
                color: root.subPage === 2 ? "#172554" : "transparent"
                border.width: root.subPage === 2 ? 1.5 : 0; border.color: "#38BDF8"
                Column {
                    anchors.centerIn: parent; spacing: 4
                    VectorIcon { kind: "bulb"; strokeColor: root.subPage === 2 ? "#F59E0B" : "#94A3B8"; anchors.horizontalCenter: parent.horizontalCenter }
                    Text { text: "LIGHTS"; color: root.subPage === 2 ? "#F8FAFC" : "#94A3B8"; font.pixelSize: 14; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                }
                MouseArea { anchors.fill: parent; onClicked: { root.wakeScreen(false); root.subPage = 2; } }
            }

            // 3. CENTER CIRCULAR THERMOSTAT DIAL -> CLIMATE & UTILITIES
            Item {
                width: 132; height: 96
                Rectangle {
                    width: 96; height: 96; radius: 48; anchors.centerIn: parent
                    color: root.primaryHvacAction === "heating" ? "#2A120A" : (root.primaryHvacAction === "cooling" ? "#0A2036" : "#0F1726")
                    border.width: 3.5
                    border.color: root.subPage === 3 ? "#38BDF8" : (root.primaryHvacAction === "heating" ? "#F97316" : "#475569")
                    Column {
                        anchors.centerIn: parent; spacing: 0
                        Text {
                            visible: root.primaryHvacAction === "heating" || root.primaryHvacAction === "cooling"
                            text: root.primaryTargetTemp + "°"
                            color: root.primaryHvacAction === "heating" ? "#FDBA74" : "#7DD3FC"
                            font.pixelSize: 14; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter
                        }
                        Text {
                            text: root.primaryCurrentTemp + "°"
                            color: "#F8FAFC"
                            font.pixelSize: (root.primaryHvacAction === "heating" || root.primaryHvacAction === "cooling") ? 28 : 32
                            font.bold: true; anchors.horizontalCenter: parent.horizontalCenter
                        }
                    }
                    MouseArea { anchors.fill: parent; onClicked: { root.wakeScreen(false); root.subPage = 3; } }
                }
            }

            // 4. SYSTEM / ASSIST
            Rectangle {
                width: 124; height: 84; radius: 18
                color: root.subPage === 4 ? "#172554" : "transparent"
                border.width: root.subPage === 4 ? 1.5 : 0; border.color: "#38BDF8"
                Column {
                    anchors.centerIn: parent; spacing: 4
                    VectorIcon { kind: "mic"; strokeColor: root.subPage === 4 ? "#38BDF8" : "#94A3B8"; anchors.horizontalCenter: parent.horizontalCenter }
                    Text { text: "SYSTEM"; color: root.subPage === 4 ? "#F8FAFC" : "#94A3B8"; font.pixelSize: 14; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                }
                MouseArea { anchors.fill: parent; onClicked: { root.wakeScreen(false); root.subPage = 4; } }
            }

            // 5. CAMERAS
            Rectangle {
                width: 124; height: 84; radius: 18
                color: root.subPage === 5 ? "#172554" : "transparent"
                border.width: root.subPage === 5 ? 1.5 : 0; border.color: "#38BDF8"
                Column {
                    anchors.centerIn: parent; spacing: 4
                    VectorIcon { kind: "camera"; strokeColor: root.subPage === 5 ? "#38BDF8" : "#94A3B8"; anchors.horizontalCenter: parent.horizontalCenter }
                    Text { text: "CAMS"; color: root.subPage === 5 ? "#F8FAFC" : "#94A3B8"; font.pixelSize: 14; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                }
                MouseArea { anchors.fill: parent; onClicked: { root.wakeScreen(false); root.subPage = 5; } }
            }
        }
    }

    // =========================================================================
    // OPTIONAL DIMMED (~20%) AMBIENT PHOTO SLIDESHOW SCREENSAVER (TOUCH-ONLY EXIT)
    // =========================================================================
    Rectangle {
        anchors.fill: parent; color: "#000000"
        visible: root.displayMode === "ambient" && root.photosEnabled && !root.fullscreenCamOpen
        z: 90

        Image {
            anchors.fill: parent; fillMode: Image.PreserveAspectCrop; cache: false; asynchronous: true
            source: root.photoUrlA
            opacity: root.photoShowB ? 0.0 : 1.0
            Behavior on opacity { NumberAnimation { duration: 1100 } }
        }
        Image {
            anchors.fill: parent; fillMode: Image.PreserveAspectCrop; cache: false; asynchronous: true
            source: root.photoUrlB
            opacity: root.photoShowB ? 1.0 : 0.0
            Behavior on opacity { NumberAnimation { duration: 1100 } }
        }

        // Anti-burn-in alternating Top <-> Bottom translucent HUD scrim
        Rectangle {
            x: 20 + root.overlayShiftX
            y: root.overlayAtBottom ? 1110 : 28
            width: 680; height: 136; radius: 24
            color: "#9905080F"; border.color: "#4494A3B8"

            Column {
                x: 24; anchors.verticalCenter: parent.verticalCenter; spacing: 4
                Text { text: root.wxTemp + "° · " + root.wxCond; color: "#F8FAFC"; font.pixelSize: 32; font.bold: true }
                Text { text: "Inside " + root.primaryCurrentTemp + "°"; color: "#CBD5E1"; font.pixelSize: 20; font.bold: true }
            }
            Column {
                anchors.right: parent.right; anchors.rightMargin: 24; anchors.verticalCenter: parent.verticalCenter; spacing: 2
                Text { text: root.clockShort; color: "#F8FAFC"; font.pixelSize: 48; font.bold: true; anchors.right: parent.right }
                Text { text: root.clockDate; color: "#CBD5E1"; font.pixelSize: 18; font.bold: true; anchors.right: parent.right }
            }
        }

        // Touch-only exit absorbs the wake tap and opens Home + Pair 0
        MouseArea {
            anchors.fill: parent
            onPressed: root.resetToHomeAndDefaultSliders(true)
        }
    }

    // =========================================================================
    // FULLSCREEN 3.5 FPS CAMERA & AUTO-MOTION POP-UP OVERLAY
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
                visible: root.hasFrontLock
                width: 332; height: 132; radius: 20; color: root.frontLocked ? "#0B261E" : "#3B1218"; border.color: root.frontLocked ? "#10B981" : "#EF4444"; border.width: 2
                Column {
                    anchors.centerIn: parent; spacing: 4
                    Text { text: root.confirmFrontLock ? "TAP AGAIN TO CONFIRM" : (root.frontLocked ? "DOOR: LOCKED" : "DOOR: UNLOCKED"); color: "#FFFFFF"; font.pixelSize: 21; font.bold: true; anchors.horizontalCenter: parent.horizontalCenter }
                    Text { text: "Tap 2x to Toggle"; color: root.frontLocked ? "#6EE7B7" : "#FCA5A5"; font.pixelSize: 16; anchors.horizontalCenter: parent.horizontalCenter }
                }
                MouseArea {
                    anchors.fill: parent
                    onClicked: {
                        if (!root.confirmFrontLock) root.confirmFrontLock = true;
                        else { root.confirmFrontLock = false; root.sendAction({ "action": "toggle_lock", "which": "front" }); }
                    }
                }
            }
        }
    }
}
