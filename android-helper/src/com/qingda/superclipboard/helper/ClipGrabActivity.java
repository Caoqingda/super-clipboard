package com.qingda.superclipboard.helper;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.OpenableColumns;
import android.view.Gravity;
import android.view.Window;
import android.view.WindowManager;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public final class ClipGrabActivity extends Activity {
    private static final int MAX_BYTES = 45 * 1024 * 1024;
    private static final ExecutorService POOL = Executors.newSingleThreadExecutor();
    private final Handler handler = new Handler(Looper.getMainLooper());
    private boolean handled = false;
    private final Runnable timeoutFinish = this::closeSilently;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        Window w = getWindow();
        if (w != null) {
            WindowManager.LayoutParams lp = w.getAttributes();
            lp.width = 1;
            lp.height = 1;
            lp.gravity = Gravity.TOP | Gravity.START;
            lp.dimAmount = 0f;
            lp.windowAnimations = 0;
            w.setAttributes(lp);
            w.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL);
        }
        overridePendingTransition(0, 0);
        handler.postDelayed(timeoutFinish, 450);
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (!hasFocus || handled) return;
        handled = true;
        handler.removeCallbacks(timeoutFinish);
        grabAndSync();
    }

    @Override
    protected void onDestroy() {
        handler.removeCallbacks(timeoutFinish);
        super.onDestroy();
    }

    private void closeSilently() {
        if (!isFinishing()) {
            finish();
            overridePendingTransition(0, 0);
        }
    }

    private void grabAndSync() {
        try {
            ClipboardManager cm = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
            if (cm == null || !cm.hasPrimaryClip()) {
                closeSilently();
                return;
            }
            ClipData cd = cm.getPrimaryClip();
            if (cd == null || cd.getItemCount() == 0) {
                closeSilently();
                return;
            }
            ClipData.Item item = cd.getItemAt(0);
            Uri uri = item.getUri();
            if (uri != null) {
                String mime = getContentResolver().getType(uri);
                if (mime != null && mime.startsWith("image/")) {
                    final String finalMime = mime;
                    final String fileName = queryName(uri);
                    // Read stream while temporary URI grant is active on this Activity, then finish immediately
                    POOL.execute(() -> {
                        byte[] bytes = readUriBytes(uri);
                        runOnUiThread(this::closeSilently);
                        if (bytes == null || bytes.length < 128) return;
                        String hash = sha256Hex(bytes);
                        if (hash.equals(MacStore.getLastClipHash(getApplicationContext()))) return;
                        MacStore.setLastClipHash(getApplicationContext(), hash);
                        pushBytes(bytes, finalMime, fileName);
                    });
                    handler.postDelayed(timeoutFinish, 600);
                    return;
                }
            }

            CharSequence cs = item.coerceToText(this);
            String text = cs != null ? cs.toString() : "";
            closeSilently();
            if (text.trim().isEmpty()) return;

            final String payload = text;
            POOL.execute(() -> {
                String hash = sha256Hex(payload.getBytes(StandardCharsets.UTF_8));
                if (hash.equals(MacStore.getLastClipHash(getApplicationContext()))
                        || hash.equals(MacStore.getLastPulledHash(getApplicationContext()))) {
                    return;
                }
                MacStore.setLastClipHash(getApplicationContext(), hash);
                SyncClient.PushSummary s = SyncClient.pushTextToOnlineMacs(getApplicationContext(), payload, "剪贴板");
                recordSuccess(s);
            });
        } catch (Exception ignored) {
            closeSilently();
        }
    }

    private void pushBytes(byte[] bytes, String mime, String fileName) {
        SyncClient.PushSummary s = SyncClient.pushBytesToOnlineMacs(getApplicationContext(), bytes, mime, fileName, "剪贴板");
        recordSuccess(s);
    }

    private void recordSuccess(SyncClient.PushSummary s) {
        if (s != null && !s.succeededNames.isEmpty()) {
            String time = new SimpleDateFormat("HH:mm:ss", Locale.getDefault()).format(new Date());
            MacStore.setLastEvent(getApplicationContext(), time + " → " + String.join("、", s.succeededNames));
            sendBroadcast(new Intent(SyncForegroundService.ACTION_BROADCAST_STATE).setPackage(getPackageName()));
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
                if (total > MAX_BYTES) return null;
                out.write(buf, 0, n);
            }
            return out.toByteArray();
        } catch (Exception e) {
            return null;
        }
    }

    private String queryName(Uri uri) {
        try (Cursor c = getContentResolver().query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                String n = c.getString(0);
                if (n != null && !n.isEmpty()) return n;
            }
        } catch (Exception ignored) {
        }
        return "clipboard.png";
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
}
