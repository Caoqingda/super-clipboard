package com.qingda.superclipboard.helper;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Build;
import android.provider.Settings;
import org.json.JSONArray;
import org.json.JSONObject;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;

public final class MacStore {
    private static final String PREFS = "superclipboard_helper_v1";
    private static final String KEY_MACS = "paired_macs";
    private static final String KEY_AUTO_CLIPBOARD = "auto_clipboard";
    private static final String KEY_AUTO_SCREENSHOT = "auto_screenshot";
    private static final String KEY_SYNC_ALL_IMAGES = "sync_all_new_images";
    private static final String KEY_AUTO_CAMERA = "auto_camera";
    private static final String KEY_DEVICE_ID = "self_device_id";
    private static final String KEY_SEEN_IDS = "seen_media_ids";
    private static final String KEY_LAST_EVENT = "last_event";
    private static final String KEY_LAST_PULLED_HASH = "last_pulled_hash";
    private static final String KEY_LAST_CLIP_HASH = "last_clip_hash";
    private static final String KEY_AUTOSTART_ACK = "autostart_ack";

    public static final class MacPeer {
        public String id;
        public String name;
        public String host;
        public int port;
        public String token;
        public boolean enabled;

        public MacPeer(String id, String name, String host, int port, String token, boolean enabled) {
            this.id = id;
            this.name = name;
            this.host = host;
            this.port = port;
            this.token = token;
            this.enabled = enabled;
        }

        public String baseUrl() {
            return "http://" + host + ":" + port;
        }
    }

    private static SharedPreferences prefs(Context ctx) {
        return ctx.getApplicationContext().getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    public static synchronized List<MacPeer> list(Context ctx) {
        List<MacPeer> out = new ArrayList<>();
        String raw = prefs(ctx).getString(KEY_MACS, "[]");
        try {
            JSONArray arr = new JSONArray(raw);
            for (int i = 0; i < arr.length(); i++) {
                JSONObject o = arr.getJSONObject(i);
                String id = o.optString("id", "");
                String host = o.optString("host", "");
                String token = o.optString("token", "");
                if (host.isEmpty() || token.isEmpty()) continue;
                if (id.isEmpty()) id = host + ":" + o.optInt("port", 21980);
                out.add(new MacPeer(
                        id,
                        o.optString("name", "Mac"),
                        host,
                        o.optInt("port", 21980),
                        token,
                        o.optBoolean("enabled", true)
                ));
            }
        } catch (Exception ignored) {
        }
        return out;
    }

    private static synchronized void saveAll(Context ctx, List<MacPeer> list) {
        JSONArray arr = new JSONArray();
        for (MacPeer m : list) {
            try {
                JSONObject o = new JSONObject();
                o.put("id", m.id);
                o.put("name", m.name);
                o.put("host", m.host);
                o.put("port", m.port);
                o.put("token", m.token);
                o.put("enabled", m.enabled);
                arr.put(o);
            } catch (Exception ignored) {
            }
        }
        prefs(ctx).edit().putString(KEY_MACS, arr.toString()).apply();
    }

    public static synchronized MacPeer upsert(Context ctx, MacPeer peer) {
        List<MacPeer> list = list(ctx);
        for (int i = 0; i < list.size(); i++) {
            MacPeer existing = list.get(i);
            boolean sameId = !peer.id.isEmpty() && peer.id.equals(existing.id);
            boolean sameToken = peer.token.equals(existing.token);
            if (sameId || sameToken) {
                existing.id = peer.id.isEmpty() ? existing.id : peer.id;
                existing.name = (peer.name == null || peer.name.isEmpty()) ? existing.name : peer.name;
                existing.host = peer.host;
                existing.port = peer.port;
                existing.token = peer.token;
                saveAll(ctx, list);
                return existing;
            }
        }
        list.add(0, peer);
        saveAll(ctx, list);
        return peer;
    }

    public static synchronized void updateEndpointByIdPrefix(Context ctx, String idPrefix, String newHost, int newPort, String newName) {
        if (idPrefix == null || idPrefix.isEmpty() || newHost == null || newHost.isEmpty()) return;
        List<MacPeer> list = list(ctx);
        boolean changed = false;
        for (MacPeer m : list) {
            if (m.id.startsWith(idPrefix) || idPrefix.startsWith(m.id)) {
                if (!newHost.equals(m.host) || m.port != newPort) {
                    m.host = newHost;
                    m.port = newPort;
                    changed = true;
                }
                if (newName != null && !newName.isEmpty() && !newName.equals(m.name)) {
                    m.name = newName;
                    changed = true;
                }
            }
        }
        if (changed) saveAll(ctx, list);
    }

    public static synchronized void setEnabled(Context ctx, String id, boolean enabled) {
        List<MacPeer> list = list(ctx);
        for (MacPeer m : list) {
            if (m.id.equals(id)) {
                m.enabled = enabled;
                break;
            }
        }
        saveAll(ctx, list);
    }

    public static synchronized void remove(Context ctx, String id) {
        List<MacPeer> list = list(ctx);
        for (int i = list.size() - 1; i >= 0; i--) {
            if (list.get(i).id.equals(id)) {
                list.remove(i);
            }
        }
        saveAll(ctx, list);
    }

    public static boolean isAutoClipboardEnabled(Context ctx) {
        return prefs(ctx).getBoolean(KEY_AUTO_CLIPBOARD, true);
    }

    public static void setAutoClipboardEnabled(Context ctx, boolean enabled) {
        prefs(ctx).edit().putBoolean(KEY_AUTO_CLIPBOARD, enabled).apply();
    }

    public static boolean isAutoScreenshotEnabled(Context ctx) {
        return prefs(ctx).getBoolean(KEY_AUTO_SCREENSHOT, true);
    }

    public static void setAutoScreenshotEnabled(Context ctx, boolean enabled) {
        prefs(ctx).edit().putBoolean(KEY_AUTO_SCREENSHOT, enabled).apply();
    }

    public static boolean isSyncAllNewImagesEnabled(Context ctx) {
        return prefs(ctx).getBoolean(KEY_SYNC_ALL_IMAGES, false);
    }

    public static void setSyncAllNewImagesEnabled(Context ctx, boolean enabled) {
        prefs(ctx).edit().putBoolean(KEY_SYNC_ALL_IMAGES, enabled).apply();
    }

    public static boolean isAutoCameraEnabled(Context ctx) {
        return prefs(ctx).getBoolean(KEY_AUTO_CAMERA, false);
    }

    public static void setAutoCameraEnabled(Context ctx, boolean enabled) {
        prefs(ctx).edit().putBoolean(KEY_AUTO_CAMERA, enabled).apply();
    }

    public static boolean isAnyMediaSyncEnabled(Context ctx) {
        return isAutoScreenshotEnabled(ctx) || isSyncAllNewImagesEnabled(ctx) || isAutoCameraEnabled(ctx);
    }

    public static boolean isAnyAutoSyncEnabled(Context ctx) {
        return isAutoClipboardEnabled(ctx) || isAnyMediaSyncEnabled(ctx);
    }

    public static synchronized String selfDeviceId(Context ctx) {
        String id = prefs(ctx).getString(KEY_DEVICE_ID, "");
        if (id == null || id.length() < 8) {
            id = "and-" + java.util.UUID.randomUUID().toString().replace("-", "").substring(0, 12);
            prefs(ctx).edit().putString(KEY_DEVICE_ID, id).apply();
        }
        return id;
    }

    public static String getLastEvent(Context ctx) {
        return prefs(ctx).getString(KEY_LAST_EVENT, "");
    }

    public static void setLastEvent(Context ctx, String event) {
        prefs(ctx).edit().putString(KEY_LAST_EVENT, event).apply();
    }

    public static String getLastPulledHash(Context ctx) {
        return prefs(ctx).getString(KEY_LAST_PULLED_HASH, "");
    }

    public static void setLastPulledHash(Context ctx, String hash) {
        prefs(ctx).edit().putString(KEY_LAST_PULLED_HASH, hash == null ? "" : hash).apply();
    }

    public static String getLastClipHash(Context ctx) {
        return prefs(ctx).getString(KEY_LAST_CLIP_HASH, "");
    }

    public static void setLastClipHash(Context ctx, String hash) {
        prefs(ctx).edit().putString(KEY_LAST_CLIP_HASH, hash == null ? "" : hash).apply();
    }

    public static boolean isAutostartAck(Context ctx) {
        return prefs(ctx).getBoolean(KEY_AUTOSTART_ACK, false);
    }

    public static void setAutostartAck(Context ctx, boolean ack) {
        prefs(ctx).edit().putBoolean(KEY_AUTOSTART_ACK, ack).apply();
    }

    public static synchronized boolean hasSeenMediaKey(Context ctx, String key) {
        String raw = prefs(ctx).getString(KEY_SEEN_IDS, "");
        if (raw.isEmpty() || key == null || key.isEmpty()) return false;
        String needle = "," + key + ",";
        return ("," + raw + ",").contains(needle);
    }

    public static synchronized void markSeenMediaKey(Context ctx, String key) {
        if (key == null || key.isEmpty()) return;
        String raw = prefs(ctx).getString(KEY_SEEN_IDS, "");
        LinkedHashSet<String> set = new LinkedHashSet<>();
        if (!raw.isEmpty()) {
            for (String s : raw.split(",")) {
                if (!s.isEmpty()) set.add(s);
            }
        }
        set.add(key);
        while (set.size() > 60) {
            String first = set.iterator().next();
            set.remove(first);
        }
        StringBuilder sb = new StringBuilder();
        for (String s : set) {
            if (sb.length() > 0) sb.append(',');
            sb.append(s);
        }
        prefs(ctx).edit().putString(KEY_SEEN_IDS, sb.toString()).apply();
    }

    public static String deviceLabel(Context ctx) {
        try {
            String custom = Settings.Global.getString(ctx.getContentResolver(), "device_name");
            if (custom != null && !custom.trim().isEmpty()) {
                return custom.trim();
            }
        } catch (Exception ignored) {
        }
        String model = Build.MODEL == null ? "Android" : Build.MODEL.trim();
        return model.isEmpty() ? "Android" : model;
    }
}
