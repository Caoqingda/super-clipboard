package com.qingda.superclipboard.helper;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ContentUris;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.database.ContentObserver;
import android.database.Cursor;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.MediaStore;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.text.SimpleDateFormat;
import java.util.Collections;
import java.util.Date;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

public final class SyncForegroundService extends Service {
    public static final String ACTION_START = "com.qingda.superclipboard.helper.START";
    public static final String ACTION_STOP = "com.qingda.superclipboard.helper.STOP";
    public static final String ACTION_BROADCAST_STATE = "com.qingda.superclipboard.helper.STATE_CHANGED";
    private static final String OLD_CHANNEL_ID = "superclipboard_sync";
    private static final String CHANNEL_ID = "superclipboard_sync_silent";
    private static final int NOTIF_ID = 21980;
    private static final int MAX_IMAGE_BYTES = 45 * 1024 * 1024;
    private static final long HEARTBEAT_IDLE_MS = 30_000L;
    private static final long HEARTBEAT_PULL_MS = 3_500L;

    private HandlerThread workerThread;
    private Handler workerHandler;
    private Handler mainHandler;
    private ExecutorService netPool;
    private ContentObserver mediaObserver;
    private ClipboardManager clipboardManager;
    private ClipboardManager.OnPrimaryClipChangedListener clipListener;
    private MacDiscovery discovery;
    private ConnectivityManager connectivityManager;
    private ConnectivityManager.NetworkCallback wifiCallback;
    private long serviceStartSec = 0L;
    private long baselineMediaId = 0L;
    private volatile boolean destroyed = false;
    private final AtomicBoolean heartbeatRunning = new AtomicBoolean(false);
    private final Set<String> inFlightKeys = Collections.synchronizedSet(new HashSet<>());
    private final Runnable scanTask = this::scanRecentScreenshots;
    private final Runnable heartbeatTask = this::scheduleHeartbeatWork;
    private final Runnable restartDiscoveryTask = this::restartDiscoveryNow;

    public static void syncServiceState(Context ctx) {
        Intent i = new Intent(ctx, SyncForegroundService.class);
        if (MacStore.isAnyAutoSyncEnabled(ctx) && !MacStore.list(ctx).isEmpty()) {
            i.setAction(ACTION_START);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                ctx.startForegroundService(i);
            } else {
                ctx.startService(i);
            }
        } else {
            ctx.stopService(i);
        }
        SyncTileService.requestRefresh(ctx);
    }

    @Override
    public void onCreate() {
        super.onCreate();
        serviceStartSec = System.currentTimeMillis() / 1000L;
        mainHandler = new Handler(Looper.getMainLooper());
        netPool = Executors.newFixedThreadPool(2);
        workerThread = new HandlerThread("sc-screenshot-worker");
        workerThread.start();
        workerHandler = new Handler(workerThread.getLooper());
        createChannel();
        startForegroundInternal("后台静默同步中");

        baselineMediaId = queryLatestImageId();
        mediaObserver = new ContentObserver(workerHandler) {
            @Override
            public void onChange(boolean selfChange, Uri uri) {
                workerHandler.removeCallbacks(scanTask);
                workerHandler.postDelayed(scanTask, 280);
            }
        };
        try {
            getContentResolver().registerContentObserver(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true, mediaObserver);
        } catch (Exception ignored) {
        }

        discovery = new MacDiscovery(this, () -> sendBroadcast(new Intent(ACTION_BROADCAST_STATE).setPackage(getPackageName())));
        if (SyncClient.isOnWifi(this)) {
            discovery.start();
        }
        registerWifiCallback();
        workerHandler.postDelayed(heartbeatTask, 1500);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STOP.equals(intent.getAction())) {
            MacStore.setAutoClipboardEnabled(this, false);
            MacStore.setAutoScreenshotEnabled(this, false);
            MacStore.setSyncAllNewImagesEnabled(this, false);
            MacStore.setAutoCameraEnabled(this, false);
            sendBroadcast(new Intent(ACTION_BROADCAST_STATE).setPackage(getPackageName()));
            SyncTileService.requestRefresh(this);
            stopSelf();
            return START_NOT_STICKY;
        }
        if (workerHandler != null && !destroyed) {
            workerHandler.removeCallbacks(heartbeatTask);
            workerHandler.postDelayed(heartbeatTask, 300);
        }
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        destroyed = true;
        workerHandler.removeCallbacksAndMessages(null);
        unregisterWifiCallback();
        unregisterClipboardListener();
        try {
            if (mediaObserver != null) {
                getContentResolver().unregisterContentObserver(mediaObserver);
            }
        } catch (Exception ignored) {
        }
        if (discovery != null) discovery.stop();
        if (netPool != null) netPool.shutdownNow();
        if (workerThread != null) workerThread.quitSafely();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    private void registerClipboardListener() {
        try {
            clipboardManager = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
            if (clipboardManager == null) return;
            clipListener = () -> {
                if (destroyed || !SyncClient.isOnWifi(this)) return;
                try {
                    if (!clipboardManager.hasPrimaryClip()) return;
                    ClipData cd = clipboardManager.getPrimaryClip();
                    if (cd == null || cd.getItemCount() == 0) return;
                    Uri uri = cd.getItemAt(0).getUri();
                    if (uri == null) return;
                    String mime = getContentResolver().getType(uri);
                    if (mime == null || !mime.startsWith("image/")) return;
                    final String finalMime = mime;
                    netPool.execute(() -> {
                        byte[] data = readUriBytes(uri);
                        if (data != null && data.length > 128) {
                            uploadWithSingleRetry(data, finalMime, "clipboard.png", "剪贴板", false);
                        }
                    });
                } catch (Exception ignored) {
                }
            };
            clipboardManager.addPrimaryClipChangedListener(clipListener);
        } catch (Exception ignored) {
        }
    }

    private void unregisterClipboardListener() {
        try {
            if (clipboardManager != null && clipListener != null) {
                clipboardManager.removePrimaryClipChangedListener(clipListener);
            }
        } catch (Exception ignored) {
        }
    }

    private void registerWifiCallback() {
        try {
            connectivityManager = (ConnectivityManager) getSystemService(CONNECTIVITY_SERVICE);
            if (connectivityManager == null) return;
            NetworkRequest req = new NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .build();
            wifiCallback = new ConnectivityManager.NetworkCallback() {
                @Override
                public void onAvailable(Network network) {
                    if (destroyed) return;
                    workerHandler.removeCallbacks(restartDiscoveryTask);
                    workerHandler.postDelayed(restartDiscoveryTask, 800);
                }

                @Override
                public void onLost(Network network) {
                    if (destroyed) return;
                    workerHandler.postDelayed(() -> {
                        if (!destroyed && !SyncClient.isOnWifi(SyncForegroundService.this) && discovery != null) {
                            discovery.stop();
                        }
                    }, 1500);
                }
            };
            connectivityManager.registerNetworkCallback(req, wifiCallback);
        } catch (Exception ignored) {
        }
    }

    private void unregisterWifiCallback() {
        try {
            if (connectivityManager != null && wifiCallback != null) {
                connectivityManager.unregisterNetworkCallback(wifiCallback);
            }
        } catch (Exception ignored) {
        }
    }

    private void restartDiscoveryNow() {
        if (destroyed || !SyncClient.isOnWifi(this)) return;
        if (discovery != null) {
            discovery.stop();
            discovery.start();
        }
        workerHandler.removeCallbacks(heartbeatTask);
        workerHandler.postDelayed(heartbeatTask, 500);
    }

    private boolean isScreenInteractive() {
        try {
            PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
            return pm == null || pm.isInteractive();
        } catch (Exception ignored) {
            return true;
        }
    }

    private void scheduleHeartbeatWork() {
        if (destroyed) return;
        if (!heartbeatRunning.compareAndSet(false, true)) return;
        netPool.execute(() -> {
            long nextDelay = HEARTBEAT_IDLE_MS;
            try {
                if (SyncClient.isOnWifi(this)) {
                    List<MacStore.MacPeer> peers = MacStore.list(this);
                    boolean hasEnabled = false;
                    for (MacStore.MacPeer p : peers) {
                        if (p.enabled) {
                            hasEnabled = true;
                            break;
                        }
                    }
                    if (hasEnabled) {
                        Map<String, SyncClient.ProbeResult> map = SyncClient.probeAll(this);
                        boolean anyMacToPhone = false;
                        for (MacStore.MacPeer peer : peers) {
                            if (!peer.enabled) continue;
                            SyncClient.ProbeResult r = map.get(peer.id);
                            if (r != null && r.online && r.macToPhone) {
                                anyMacToPhone = true;
                                pullLatestFromMac(peer);
                            }
                        }
                        if (anyMacToPhone && isScreenInteractive()) {
                            nextDelay = HEARTBEAT_PULL_MS;
                        }
                    }
                }
            } catch (Exception ignored) {
            } finally {
                heartbeatRunning.set(false);
                if (!destroyed) {
                    workerHandler.removeCallbacks(heartbeatTask);
                    workerHandler.postDelayed(heartbeatTask, nextDelay);
                }
            }
        });
    }

    private void pullLatestFromMac(MacStore.MacPeer peer) {
        SyncClient.LatestClip latest = SyncClient.fetchLatest(this, peer);
        if (latest == null || latest.hash.isEmpty()) return;
        String lastHash = MacStore.getLastPulledHash(this);
        if (latest.hash.equals(lastHash)) return;
        String selfLabel = MacStore.deviceLabel(this);
        if (latest.app != null && (latest.app.equalsIgnoreCase(selfLabel)
                || latest.app.toLowerCase(Locale.ROOT).startsWith(selfLabel.toLowerCase(Locale.ROOT) + " ·"))) {
            MacStore.setLastPulledHash(this, latest.hash);
            return;
        }
        MacStore.setLastPulledHash(this, latest.hash);
        long ageMs = System.currentTimeMillis() - latest.timeMs;
        if (!"text".equals(latest.kind) || latest.body.isEmpty() || ageMs > 90_000L || ageMs < -30_000L) {
            return;
        }
        final String textToCopy = latest.body;
        // Record raw UTF-8 SHA-256 before writing clipboard so AccessibilityService never echoes pulled Mac text back
        MacStore.setLastClipHash(this, sha256Hex(textToCopy.getBytes(StandardCharsets.UTF_8)));
        mainHandler.post(() -> {
            try {
                ClipboardManager cm = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
                if (cm != null) {
                    cm.setPrimaryClip(ClipData.newPlainText("Mac", textToCopy));
                }
            } catch (Exception ignored) {
            }
        });
    }

    private static String sha256Hex(byte[] data) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] dig = md.digest(data);
            StringBuilder sb = new StringBuilder(dig.length * 2);
            for (byte b : dig) {
                sb.append(String.format(Locale.ROOT, "%02x", b & 0xff));
            }
            return sb.toString();
        } catch (Exception e) {
            return String.valueOf(data.length);
        }
    }

    private void createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
            if (nm == null) return;
            try {
                nm.deleteNotificationChannel(OLD_CHANNEL_ID);
            } catch (Exception ignored) {
            }
            NotificationChannel ch = new NotificationChannel(
                    CHANNEL_ID, "后台静默同步", NotificationManager.IMPORTANCE_MIN);
            ch.setDescription("静默保持后台同步，不弹横幅不打扰");
            ch.setSound(null, null);
            ch.enableVibration(false);
            ch.enableLights(false);
            ch.setShowBadge(false);
            ch.setLockscreenVisibility(Notification.VISIBILITY_SECRET);
            nm.createNotificationChannel(ch);
        }
    }

    @SuppressWarnings("deprecation")
    private Notification buildNotification(String text) {
        Intent openIntent = new Intent(this, MainActivity.class);
        PendingIntent openPi = PendingIntent.getActivity(
                this, 0, openIntent, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        Notification.Builder b = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this);
        b.setSmallIcon(R.drawable.ic_stat_clip)
                .setContentTitle("超级剪贴板后台运行中")
                .setContentText(text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setPriority(Notification.PRIORITY_MIN)
                .setVisibility(Notification.VISIBILITY_SECRET)
                .setContentIntent(openPi);
        return b.build();
    }

    private void startForegroundInternal(String text) {
        Notification n = buildNotification(text);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC);
        } else {
            startForeground(NOTIF_ID, n);
        }
    }

    private long queryLatestImageId() {
        String[] proj = {MediaStore.Images.Media._ID};
        try (Cursor c = getContentResolver().query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                proj,
                null,
                null,
                MediaStore.Images.Media._ID + " DESC")) {
            if (c != null && c.moveToFirst()) {
                return c.getLong(0);
            }
        } catch (Exception ignored) {
        }
        return 0L;
    }

    private void scanRecentScreenshots() {
        boolean wantScreenshots = MacStore.isAutoScreenshotEnabled(this);
        boolean wantSavedImages = MacStore.isSyncAllNewImagesEnabled(this);
        boolean wantCamera = MacStore.isAutoCameraEnabled(this);
        if (!wantScreenshots && !wantSavedImages && !wantCamera) return;
        if (!SyncClient.isOnWifi(this)) return;

        long cutoffSec = (System.currentTimeMillis() / 1000L) - 25L;
        String[] proj = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                ? new String[]{
                        MediaStore.Images.Media._ID,
                        MediaStore.Images.Media.DISPLAY_NAME,
                        MediaStore.Images.Media.MIME_TYPE,
                        MediaStore.Images.Media.RELATIVE_PATH,
                        MediaStore.Images.Media.IS_PENDING,
                        MediaStore.Images.Media.SIZE,
                        MediaStore.Images.Media.DATE_ADDED,
                        MediaStore.Images.Media.DATE_MODIFIED
                }
                : new String[]{
                        MediaStore.Images.Media._ID,
                        MediaStore.Images.Media.DISPLAY_NAME,
                        MediaStore.Images.Media.MIME_TYPE,
                        MediaStore.Images.Media.DATA,
                        MediaStore.Images.Media.SIZE,
                        MediaStore.Images.Media.DATE_ADDED,
                        MediaStore.Images.Media.DATE_MODIFIED
                };

        String selection = MediaStore.Images.Media.DATE_ADDED + " >= ? OR " + MediaStore.Images.Media.DATE_MODIFIED + " >= ?";
        String[] args = new String[]{String.valueOf(cutoffSec), String.valueOf(cutoffSec)};

        try (Cursor c = getContentResolver().query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                proj,
                selection,
                args,
                MediaStore.Images.Media._ID + " DESC, " + MediaStore.Images.Media.DATE_MODIFIED + " DESC")) {
            if (c == null) return;
            int checked = 0;
            int addedCol = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ? 6 : 5;
            int modCol = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ? 7 : 6;
            while (c.moveToNext() && checked < 6) {
                checked++;
                long id = c.getLong(0);
                long dateAdded = c.getLong(addedCol);
                long dateMod = c.getLong(modCol);
                boolean isNewRow = id > baselineMediaId;
                boolean isFreshlyModified = dateMod > serviceStartSec && dateMod >= cutoffSec;
                if (!isNewRow && !isFreshlyModified) continue;

                String key = id + "_" + Math.max(dateAdded, dateMod);
                if (MacStore.hasSeenMediaKey(this, key) || inFlightKeys.contains(key)) continue;

                String name = c.getString(1) != null ? c.getString(1) : "image.png";
                String mime = c.getString(2) != null ? c.getString(2) : "image/png";
                String path = c.getString(3) != null ? c.getString(3) : "";
                boolean isShot = looksLikeScreenshotOrClipboard(path, name);
                boolean isCamera = !isShot && looksLikeCameraPhoto(path);
                String sourceTag;
                if (isShot) {
                    if (!wantScreenshots) continue;
                    sourceTag = "截屏";
                } else if (isCamera) {
                    if (!wantCamera) continue;
                    sourceTag = "相机";
                } else {
                    if (!wantSavedImages) continue;
                    sourceTag = "图片保存";
                }

                inFlightKeys.add(key);
                waitAndUploadScreenshot(id, key, name, mime, sourceTag, 0);
            }
        } catch (Exception ignored) {
        }
    }

    private boolean looksLikeScreenshotOrClipboard(String path, String name) {
        String s = (path + "/" + name).toLowerCase(Locale.ROOT);
        return s.contains("screenshot") || s.contains("screencap") || s.contains("截屏") || s.contains("截图")
                || s.contains("clipboard") || s.contains("剪贴板");
    }

    private boolean looksLikeCameraPhoto(String path) {
        String p = (path == null ? "" : path).toLowerCase(Locale.ROOT).replace('\\', '/');
        return p.contains("dcim/camera") || p.startsWith("camera/") || p.contains("/camera/")
                || p.contains("dcim/100andro") || p.contains("dcim/opencamera");
    }

    private void waitAndUploadScreenshot(long id, String key, String name, String mime, String sourceTag, int attempt) {
        if (destroyed) {
            inFlightKeys.remove(key);
            return;
        }
        Uri uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id);
        boolean pending = false;
        long size = 0;
        String[] proj = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                ? new String[]{MediaStore.Images.Media.IS_PENDING, MediaStore.Images.Media.SIZE}
                : new String[]{MediaStore.Images.Media.SIZE};
        try (Cursor c = getContentResolver().query(uri, proj, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    pending = c.getInt(0) != 0;
                    size = c.getLong(1);
                } else {
                    size = c.getLong(0);
                }
            }
        } catch (Exception ignored) {
        }

        if ((pending || size <= 0) && attempt < 12) {
            workerHandler.postDelayed(() -> waitAndUploadScreenshot(id, key, name, mime, sourceTag, attempt + 1), 350);
            return;
        }

        byte[] data = readUriBytes(uri);
        if ((data == null || data.length < 128) && attempt < 12) {
            workerHandler.postDelayed(() -> waitAndUploadScreenshot(id, key, name, mime, sourceTag, attempt + 1), 350);
            return;
        }
        inFlightKeys.remove(key);
        if (data == null || data.length == 0 || data.length > MAX_IMAGE_BYTES) return;

        MacStore.markSeenMediaKey(this, key);
        if (id > baselineMediaId) baselineMediaId = id;
        if (!SyncClient.isOnWifi(this)) return;

        final byte[] payload = data;
        netPool.execute(() -> uploadWithSingleRetry(payload, mime, name, sourceTag, false));
    }

    private void uploadWithSingleRetry(byte[] data, String mime, String name, String sourceTag, boolean isRetry) {
        SyncClient.PushSummary summary = SyncClient.pushBytesToOnlineMacs(this, data, mime, name, sourceTag);
        if (!summary.succeededNames.isEmpty()) {
            String time = new SimpleDateFormat("HH:mm:ss", Locale.getDefault()).format(new Date());
            String targets = String.join("、", summary.succeededNames);
            MacStore.setLastEvent(this, time + " → " + targets);
            sendBroadcast(new Intent(ACTION_BROADCAST_STATE).setPackage(getPackageName()));
        } else if (!isRetry && !destroyed && SyncClient.isOnWifi(this)) {
            workerHandler.postDelayed(() -> {
                if (!destroyed && SyncClient.isOnWifi(this)) {
                    netPool.execute(() -> uploadWithSingleRetry(data, mime, name, sourceTag, true));
                }
            }, 1500);
        }
    }

    private byte[] readUriBytes(Uri uri) {
        try (InputStream is = getContentResolver().openInputStream(uri)) {
            if (is == null) return null;
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[16384];
            int total = 0;
            int n;
            while ((n = is.read(buf)) >= 0) {
                total += n;
                if (total > MAX_IMAGE_BYTES) return null;
                out.write(buf, 0, n);
            }
            return out.toByteArray();
        } catch (Exception e) {
            return null;
        }
    }
}
