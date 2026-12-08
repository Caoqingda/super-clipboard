package com.qingda.superclipboard.helper;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.Uri;
import org.json.JSONObject;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

public final class SyncClient {
    private static final ExecutorService POOL = Executors.newCachedThreadPool();

    public static boolean isOnWifi(Context ctx) {
        try {
            ConnectivityManager cm = (ConnectivityManager) ctx.getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm == null) return true;
            Network active = cm.getActiveNetwork();
            if (active == null) return false;
            NetworkCapabilities caps = cm.getNetworkCapabilities(active);
            return caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI);
        } catch (Exception ignored) {
            return true;
        }
    }

    public static final class ProbeResult {
        public final boolean online;
        public final boolean revoked;
        public final boolean phoneToMac;
        public final boolean macToPhone;
        public final String deviceId;
        public final String hostName;
        public final String ip;
        public final int port;
        public final String error;

        public ProbeResult(boolean online, boolean revoked, boolean phoneToMac, boolean macToPhone, String deviceId, String hostName, String ip, int port, String error) {
            this.online = online;
            this.revoked = revoked;
            this.phoneToMac = phoneToMac;
            this.macToPhone = macToPhone;
            this.deviceId = deviceId;
            this.hostName = hostName;
            this.ip = ip;
            this.port = port;
            this.error = error;
        }
    }

    public static final class LatestClip {
        public final String hash;
        public final String kind;
        public final String body;
        public final long timeMs;
        public final String app;

        public LatestClip(String hash, String kind, String body, long timeMs, String app) {
            this.hash = hash;
            this.kind = kind;
            this.body = body;
            this.timeMs = timeMs;
            this.app = app;
        }
    }

    public static final class PushSummary {
        public final List<String> succeededNames;
        public final int attempted;
        public final String firstError;

        public PushSummary(List<String> succeededNames, int attempted, String firstError) {
            this.succeededNames = succeededNames;
            this.attempted = attempted;
            this.firstError = firstError;
        }
    }

    public static ProbeResult probe(Context ctx, MacStore.MacPeer peer) {
        return probe(ctx, peer, false);
    }

    public static ProbeResult probe(Context ctx, MacStore.MacPeer peer, boolean rebind) {
        HttpURLConnection conn = null;
        try {
            URL url = new URL(peer.baseUrl() + "/api/config" + (rebind ? "?rebind=1" : ""));
            conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("GET");
            conn.setConnectTimeout(2500);
            conn.setReadTimeout(2500);
            conn.setRequestProperty("X-Sync-Token", peer.token);
            conn.setRequestProperty("X-Device-Id", MacStore.selfDeviceId(ctx));
            conn.setRequestProperty("X-Device-Name", URLEncoder.encode(MacStore.deviceLabel(ctx), "UTF-8").replace("+", "%20"));
            int code = conn.getResponseCode();
            if (code == 200) {
                String body = readAll(conn.getInputStream());
                JSONObject obj = new JSONObject(body);
                if (obj.optBoolean("ok", false)) {
                    return new ProbeResult(
                            true,
                            false,
                            obj.optBoolean("phoneToMac", true),
                            obj.optBoolean("macToPhone", false),
                            obj.optString("deviceId", peer.id),
                            obj.optString("host", peer.name),
                            obj.optString("ip", peer.host),
                            obj.optInt("port", peer.port),
                            ""
                    );
                }
            }
            if (code == 403 || code == 401) {
                return new ProbeResult(false, true, false, false, peer.id, peer.name, peer.host, peer.port, "已断开，请重新扫码");
            }
            return new ProbeResult(false, false, false, false, peer.id, peer.name, peer.host, peer.port, "HTTP " + code);
        } catch (Exception e) {
            return new ProbeResult(false, false, false, false, peer.id, peer.name, peer.host, peer.port, e.getMessage());
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    public static LatestClip fetchLatest(Context ctx, MacStore.MacPeer peer) {
        HttpURLConnection conn = null;
        try {
            URL url = new URL(peer.baseUrl() + "/api/latest");
            conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("GET");
            conn.setConnectTimeout(2000);
            conn.setReadTimeout(2000);
            conn.setRequestProperty("X-Sync-Token", peer.token);
            conn.setRequestProperty("X-Device-Id", MacStore.selfDeviceId(ctx));
            conn.setRequestProperty("X-Device-Name", URLEncoder.encode(MacStore.deviceLabel(ctx), "UTF-8").replace("+", "%20"));
            if (conn.getResponseCode() != 200) return null;
            String body = readAll(conn.getInputStream());
            JSONObject obj = new JSONObject(body);
            if (!obj.optBoolean("ok", false)) return null;
            JSONObject item = obj.optJSONObject("item");
            if (item == null) return null;
            return new LatestClip(
                    item.optString("hash", ""),
                    item.optString("kind", ""),
                    item.optString("body", ""),
                    item.optLong("time", 0L),
                    item.optString("app", "")
            );
        } catch (Exception ignored) {
            return null;
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    public static Map<String, ProbeResult> probeAll(Context ctx) {
        List<MacStore.MacPeer> peers = MacStore.list(ctx);
        Map<String, ProbeResult> results = new ConcurrentHashMap<>();
        if (peers.isEmpty()) return results;
        CountDownLatch latch = new CountDownLatch(peers.size());
        for (MacStore.MacPeer peer : peers) {
            POOL.execute(() -> {
                try {
                    ProbeResult r = probe(ctx, peer);
                    results.put(peer.id, r);
                    if (r.online && r.hostName != null && !r.hostName.isEmpty() && !r.hostName.equals(peer.name)) {
                        MacStore.updateEndpointByIdPrefix(ctx, peer.id, peer.host, peer.port, r.hostName);
                    }
                } finally {
                    latch.countDown();
                }
            });
        }
        try {
            latch.await(3500, TimeUnit.MILLISECONDS);
        } catch (InterruptedException ignored) {
        }
        return results;
    }

    public static PushSummary pushBytesToOnlineMacs(Context ctx, byte[] data, String contentType, String fileName) {
        return pushBytesToOnlineMacs(ctx, data, contentType, fileName, null);
    }

    public static PushSummary pushBytesToOnlineMacs(Context ctx, byte[] data, String contentType, String fileName, String sourceTag) {
        List<MacStore.MacPeer> all = MacStore.list(ctx);
        List<MacStore.MacPeer> enabled = new ArrayList<>();
        for (MacStore.MacPeer m : all) {
            if (m.enabled) enabled.add(m);
        }
        if (enabled.isEmpty()) {
            return new PushSummary(Collections.emptyList(), 0, "尚未绑定或启用电脑");
        }
        String deviceId = MacStore.selfDeviceId(ctx);
        String deviceName = MacStore.deviceLabel(ctx);
        List<String> okNames = Collections.synchronizedList(new ArrayList<>());
        String[] firstErr = new String[]{""};
        CountDownLatch latch = new CountDownLatch(enabled.size());
        for (MacStore.MacPeer peer : enabled) {
            POOL.execute(() -> {
                try {
                    String err = postOnce(peer, data, contentType, fileName, deviceId, deviceName, sourceTag);
                    if (err == null) {
                        okNames.add(peer.name);
                    } else if (!err.isEmpty() && firstErr[0].isEmpty()) {
                        firstErr[0] = err;
                    }
                } finally {
                    latch.countDown();
                }
            });
        }
        try {
            latch.await(15, TimeUnit.SECONDS);
        } catch (InterruptedException ignored) {
        }
        return new PushSummary(okNames, enabled.size(), firstErr[0]);
    }

    public static PushSummary pushTextToOnlineMacs(Context ctx, String text) {
        return pushTextToOnlineMacs(ctx, text, null);
    }

    public static PushSummary pushTextToOnlineMacs(Context ctx, String text, String sourceTag) {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        return pushBytesToOnlineMacs(ctx, bytes, "text/plain; charset=utf-8", null, sourceTag);
    }

    private static String postOnce(MacStore.MacPeer peer, byte[] data, String contentType, String fileName, String deviceId, String deviceName, String sourceTag) {
        HttpURLConnection conn = null;
        try {
            URL url = new URL(peer.baseUrl() + "/api/push");
            conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("POST");
            conn.setDoOutput(true);
            conn.setConnectTimeout(2500);
            conn.setReadTimeout(12000);
            conn.setFixedLengthStreamingMode(data.length);
            conn.setRequestProperty("X-Sync-Token", peer.token);
            conn.setRequestProperty("Content-Type", contentType != null ? contentType : "application/octet-stream");
            conn.setRequestProperty("X-Device-Id", deviceId);
            conn.setRequestProperty("X-Device-Name", URLEncoder.encode(deviceName, "UTF-8").replace("+", "%20"));
            if (sourceTag != null && !sourceTag.isEmpty()) {
                conn.setRequestProperty("X-Sync-Source", URLEncoder.encode(sourceTag, "UTF-8").replace("+", "%20"));
            }
            if (fileName != null && !fileName.isEmpty()) {
                conn.setRequestProperty("X-File-Name", URLEncoder.encode(fileName, "UTF-8").replace("+", "%20"));
            }
            try (OutputStream os = conn.getOutputStream()) {
                os.write(data);
                os.flush();
            }
            int code = conn.getResponseCode();
            if (code == 200) return null;
            InputStream errStream = conn.getErrorStream();
            if (errStream != null) {
                try {
                    String errBody = readAll(errStream);
                    JSONObject obj = new JSONObject(errBody);
                    String msg = obj.optString("error", "");
                    if (!msg.isEmpty()) return msg;
                } catch (Exception ignored) {
                }
            }
            if (code == 401 || code == 403) return peer.name + " 已断开或暂停接收";
            return "HTTP " + code;
        } catch (Exception e) {
            return e.getMessage() != null ? e.getMessage() : "网络异常";
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    public static MacStore.MacPeer parsePairInput(String raw) {
        if (raw == null) return null;
        String s = raw.trim();
        if (s.isEmpty()) return null;
        try {
            Uri uri = Uri.parse(s);
            String scheme = uri.getScheme();
            if ("superclip".equalsIgnoreCase(scheme)) {
                String id = safe(uri.getQueryParameter("id"));
                String name = safe(uri.getQueryParameter("name"));
                String host = safe(uri.getQueryParameter("host"));
                String portStr = safe(uri.getQueryParameter("port"));
                String token = safe(uri.getQueryParameter("token"));
                if (host.isEmpty() || token.isEmpty()) return null;
                int port = portStr.isEmpty() ? 21980 : Integer.parseInt(portStr);
                if (id.isEmpty()) id = host + ":" + port;
                if (name.isEmpty()) name = host;
                return new MacStore.MacPeer(id, name, host, port, token, true);
            }
            if ("http".equalsIgnoreCase(scheme) || "https".equalsIgnoreCase(scheme)) {
                String host = safe(uri.getHost());
                int port = uri.getPort() > 0 ? uri.getPort() : 21980;
                String token = safe(uri.getQueryParameter("token"));
                if (host.isEmpty() || token.isEmpty()) return null;
                return new MacStore.MacPeer(host + ":" + port, host, host, port, token, true);
            }
        } catch (Exception ignored) {
        }
        return null;
    }

    private static String safe(String s) {
        return s == null ? "" : s.trim();
    }

    private static String readAll(InputStream is) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buf = new byte[4096];
        int n;
        while ((n = is.read(buf)) >= 0) {
            out.write(buf, 0, n);
        }
        return new String(out.toByteArray(), StandardCharsets.UTF_8);
    }
}
