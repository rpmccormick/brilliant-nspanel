package io.unifiedwall.nspanel;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.media.AudioFormat;
import android.media.AudioRecord;
import android.media.MediaRecorder;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.InputType;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.webkit.JavascriptInterface;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.EditText;
import android.widget.FrameLayout;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Fullscreen immersive launcher for SONOFF NSPanel Pro (480x480 Android 8.1+).
 * Loads the Unified Wall OS V2 shell from nspanel_hub.py (`http://<hub-ip>:8790/v1/panel/ui?panel=nspro`)
 * with zero Home Assistant credentials stored on the wall panel.
 */
public class MainActivity extends Activity {
    private static final String PREFS_NAME = "unified_wall_prefs";
    private static final String KEY_PANEL_URL = "panel_url";
    private static final String FALLBACK_PANEL_URL = "http://192.168.1.50:8790/v1/panel/ui?panel=nspro";
    private static final int VOICE_UDP_PORT = 8092;

    private WebView webView;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final AtomicBoolean micActive = new AtomicBoolean(false);
    private Thread micThread;
    private boolean loadFailed = false;

    private final Runnable retryRunnable = new Runnable() {
        @Override
        public void run() {
            if (webView != null && loadFailed) {
                loadFailed = false;
                webView.loadUrl(getSavedUrl());
            }
        }
    };

    @SuppressLint({"SetJavaScriptEnabled", "AddJavascriptInterface"})
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN);
        applyImmersive();

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.parseColor("#070B12"));

        webView = new WebView(this);
        webView.setBackgroundColor(Color.parseColor("#070B12"));
        webView.setOverScrollMode(View.OVER_SCROLL_NEVER);
        webView.setVerticalScrollBarEnabled(false);
        webView.setHorizontalScrollBarEnabled(false);

        WebSettings ws = webView.getSettings();
        ws.setJavaScriptEnabled(true);
        ws.setDomStorageEnabled(true);
        ws.setDatabaseEnabled(true);
        ws.setMediaPlaybackRequiresUserGesture(false);
        ws.setCacheMode(WebSettings.LOAD_NO_CACHE);
        ws.setMixedContentMode(WebSettings.MIXED_CONTENT_ALWAYS_ALLOW);
        ws.setUseWideViewPort(true);
        ws.setLoadWithOverviewMode(true);
        ws.setTextZoom(100);

        webView.addJavascriptInterface(new PanelBridge(), "UnifiedPanelBridge");
        webView.setWebViewClient(new WebViewClient() {
            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                if (request != null && request.isForMainFrame()) {
                    loadFailed = true;
                    mainHandler.removeCallbacks(retryRunnable);
                    mainHandler.postDelayed(retryRunnable, 3000);
                }
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                if (url != null && url.startsWith("http")) {
                    loadFailed = false;
                }
            }
        });

        root.addView(webView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
        ));
        setContentView(root);

        String targetUrl = resolveUrl(getIntent());
        if (targetUrl == null) {
            promptForHubUrl();
        } else {
            webView.loadUrl(targetUrl);
        }
    }

    private SharedPreferences prefs() {
        return getSharedPreferences(PREFS_NAME, MODE_PRIVATE);
    }

    private String getSavedUrl() {
        return prefs().getString(KEY_PANEL_URL, FALLBACK_PANEL_URL);
    }

    private String resolveUrl(Intent intent) {
        if (intent != null && intent.getDataString() != null && intent.getDataString().startsWith("http")) {
            String url = intent.getDataString();
            prefs().edit().putString(KEY_PANEL_URL, url).apply();
            return url;
        }
        if (intent != null && intent.getStringExtra("hub_url") != null) {
            String url = intent.getStringExtra("hub_url");
            prefs().edit().putString(KEY_PANEL_URL, url).apply();
            return url;
        }
        return prefs().contains(KEY_PANEL_URL) ? getSavedUrl() : null;
    }

    private void promptForHubUrl() {
        final EditText input = new EditText(this);
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        input.setText(FALLBACK_PANEL_URL);
        new AlertDialog.Builder(this)
                .setTitle("Unified Wall OS Hub URL")
                .setMessage("Enter your LAN nspanel_hub.py URL (or push via adb shell am start -d <url>):")
                .setView(input)
                .setCancelable(false)
                .setPositiveButton("Connect", (dialog, which) -> {
                    String url = input.getText().toString().trim();
                    if (url.isEmpty()) url = FALLBACK_PANEL_URL;
                    prefs().edit().putString(KEY_PANEL_URL, url).apply();
                    applyImmersive();
                    if (webView != null) webView.loadUrl(url);
                })
                .show();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        applyImmersive();
        String nextUrl = resolveUrl(intent);
        if (webView != null && nextUrl != null && !nextUrl.equals(webView.getUrl())) {
            webView.loadUrl(nextUrl);
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        applyImmersive();
        if (webView != null) {
            webView.onResume();
            if (loadFailed) mainHandler.post(retryRunnable);
        }
    }

    @Override
    protected void onPause() {
        stopMicInternal();
        if (webView != null) webView.onPause();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        stopMicInternal();
        mainHandler.removeCallbacksAndMessages(null);
        if (webView != null) {
            webView.destroy();
            webView = null;
        }
        super.onDestroy();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) applyImmersive();
    }

    private void applyImmersive() {
        View decor = getWindow().getDecorView();
        decor.setSystemUiVisibility(
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                        | View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                        | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                        | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_FULLSCREEN
        );
    }

    private void startMicInternal() {
        if (!micActive.compareAndSet(false, true)) return;
        final String savedUrl = getSavedUrl();
        micThread = new Thread(() -> {
            AudioRecord rec = null;
            DatagramSocket sock = null;
            try {
                Uri parsed = Uri.parse(savedUrl);
                String host = parsed.getHost();
                if (host == null || host.isEmpty()) return;

                final int sr = 16000;
                final int minBuf = AudioRecord.getMinBufferSize(sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT);
                rec = new AudioRecord(MediaRecorder.AudioSource.MIC, sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, Math.max(minBuf, 6400));
                if (rec.getState() != AudioRecord.STATE_INITIALIZED) return;

                sock = new DatagramSocket();
                InetAddress dst = InetAddress.getByName(host);
                byte[] pkt = new byte[16 + 1600];
                byte[] magic = "UWALLnspro".getBytes(StandardCharsets.US_ASCII);
                System.arraycopy(magic, 0, pkt, 0, magic.length);
                byte[] pcm = new byte[1600];

                rec.startRecording();
                long deadline = System.currentTimeMillis() + 20000L;
                while (micActive.get() && System.currentTimeMillis() < deadline) {
                    int n = rec.read(pcm, 0, pcm.length);
                    if (n > 1) {
                        int even = (n / 2) * 2;
                        System.arraycopy(pcm, 0, pkt, 16, even);
                        sock.send(new DatagramPacket(pkt, 16 + even, dst, VOICE_UDP_PORT));
                    }
                }
            } catch (Throwable ignored) {
            } finally {
                micActive.set(false);
                if (rec != null) {
                    try { rec.stop(); } catch (Throwable ignored) {}
                    try { rec.release(); } catch (Throwable ignored) {}
                }
                if (sock != null) {
                    try { sock.close(); } catch (Throwable ignored) {}
                }
            }
        }, "UnifiedWall-Mic");
        micThread.setDaemon(true);
        micThread.start();
    }

    private void stopMicInternal() {
        micActive.set(false);
    }

    public final class PanelBridge {
        @JavascriptInterface
        public void startMicStream() { startMicInternal(); }

        @JavascriptInterface
        public void stopMicStream() { stopMicInternal(); }

        @JavascriptInterface
        public String getPanelId() { return "nspro"; }

        @JavascriptInterface
        public void setAmbientScreenState(final boolean keepOn, final float brightnessFrac) {
            mainHandler.post(() -> {
                try {
                    Window w = getWindow();
                    if (w == null) return;
                    if (keepOn) w.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
                    else w.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
                    WindowManager.LayoutParams lp = w.getAttributes();
                    float clamped = (brightnessFrac < 0.0f) ? -1.0f : Math.max(0.02f, Math.min(1.0f, brightnessFrac));
                    if (Math.abs(lp.screenBrightness - clamped) > 0.01f) {
                        lp.screenBrightness = clamped;
                        w.setAttributes(lp);
                    }
                } catch (Throwable ignored) {}
            });
        }
    }
}
