package com.qingda.superclipboard.helper;

import android.accessibilityservice.AccessibilityService;
import android.app.Notification;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.database.Cursor;
import android.graphics.PixelFormat;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.OpenableColumns;
import android.provider.Settings;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.widget.EditText;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public final class ClipboardAccessibilityService extends AccessibilityService {
    private static final long CLICK_DELAY_MS = 45L;
    private static final long COOLDOWN_MS = 500L;
    private static final int MAX_BYTES = 45 * 1024 * 1024;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final ExecutorService pool = Executors.newSingleThreadExecutor();
    private long lastGrabMs = 0L;
    private View activeOverlayView = null;
    private final Runnable grabTask = this::grabViaOverlay;

    @Override
    public void onAccessibilityEvent(AccessibilityEvent event) {
        if (event == null) return;
        CharSequence pkg = event.getPackageName();
        if (pkg != null && getPackageName().contentEquals(pkg)) return;
        if (!MacStore.isAutoClipboardEnabled(this)) return;
        if (!SyncClient.isOnWifi(this) || MacStore.list(this).isEmpty()) return;

        int type = event.getEventType();
        if (type == AccessibilityEvent.TYPE_VIEW_CLICKED) {
            if (findCopyClickLabel(event) != null) {
                scheduleGrab(CLICK_DELAY_MS);
            }
        } else if (type == AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED
                || type == AccessibilityEvent.TYPE_ANNOUNCEMENT) {
            if (!(event.getParcelableData() instanceof Notification)) {
                if (findCopyToastText(event) != null) {
                    scheduleGrab(0L);
                }
            }
        } else if (type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            String pkgStr = pkg != null ? pkg.toString() : "";
            if (pkgStr.contains("systemui") || pkgStr.contains("clipboard")) {
                if (findCopyToastText(event) != null) {
                    scheduleGrab(0L);
                }
            }
        }
    }

    @Override
    public void onInterrupt() {
        handler.removeCallbacksAndMessages(null);
        removeOverlaySafe();
    }

    @Override
    public void onDestroy() {
        handler.removeCallbacksAndMessages(null);
        removeOverlaySafe();
        pool.shutdownNow();
        super.onDestroy();
    }

    private void scheduleGrab(long delayMs) {
        long now = System.currentTimeMillis();
        if (now - lastGrabMs < COOLDOWN_MS) return;
        handler.removeCallbacks(grabTask);
        if (delayMs <= 0L) {
            grabViaOverlay();
        } else {
            handler.postDelayed(grabTask, delayMs);
        }
    }

    private void grabViaOverlay() {
        long now = System.currentTimeMillis();
        if (now - lastGrabMs < COOLDOWN_MS) return;
        lastGrabMs = now;
        removeOverlaySafe();

        WindowManager wm = (WindowManager) getSystemService(WINDOW_SERVICE);
        if (wm == null) {
            fallbackLaunchActivity();
            return;
        }

        boolean useAppOverlay = Settings.canDrawOverlays(this);
        int winType = useAppOverlay
                ? WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                : WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY;

        final boolean[] done = new boolean[]{false};
        final EditText probe = new EditText(this) {
            @Override
            public void onWindowFocusChanged(boolean hasWindowFocus) {
                super.onWindowFocusChanged(hasWindowFocus);
                if (!hasWindowFocus || done[0]) return;
                done[0] = true;
                // Defer reading & removing the overlay to the next Looper tick so ViewRootImpl.handleWindowFocusChanged finishes cleanly
                final View self = this;
                handler.post(() -> tryReadClipboard(self, 0));
            }
        };
        probe.setBackground(null);
        probe.setCursorVisible(false);
        probe.setShowSoftInputOnFocus(false);
        probe.setFocusable(true);
        probe.setFocusableInTouchMode(true);

        WindowManager.LayoutParams lp = new WindowManager.LayoutParams(
                2,
                2,
                winType,
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL
                        | WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH,
                PixelFormat.TRANSLUCENT
        );
        lp.gravity = Gravity.TOP | Gravity.START;
        lp.alpha = 0.01f;
        lp.windowAnimations = 0;

        try {
            activeOverlayView = probe;
            wm.addView(probe, lp);
            probe.requestFocus();
            handler.postDelayed(() -> {
                if (!done[0]) {
                    done[0] = true;
                    removeOverlayView(probe);
                    fallbackLaunchActivity();
                }
            }, 260L);
        } catch (Exception e) {
            activeOverlayView = null;
            fallbackLaunchActivity();
        }
    }

    private void tryReadClipboard(View probe, int attempt) {
        try {
            ClipboardManager cm = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
            ClipData cd = (cm != null && cm.hasPrimaryClip()) ? cm.getPrimaryClip() : null;
            if (cd == null || cd.getItemCount() == 0) {
                if (attempt == 0 && activeOverlayView == probe) {
                    // Retry once after 45ms in case WindowManagerService focus hasn't propagated to ClipboardService yet
                    handler.postDelayed(() -> tryReadClipboard(probe, 1), 45L);
                    return;
                }
                removeOverlayView(probe);
                return;
            }
            ClipData.Item item = cd.getItemAt(0);
            Uri uri = item.getUri();
            if (uri != null) {
                String mime = getContentResolver().getType(uri);
                if (mime != null && mime.startsWith("image/")) {
                    final String finalMime = mime;
                    final String fileName = queryName(uri);
                    pool.execute(() -> {
                        try {
                            byte[] bytes = readUriBytes(uri);
                            handler.post(() -> removeOverlayView(probe));
                            if (bytes == null || bytes.length < 128) return;
                            String hash = sha256Hex(bytes);
                            if (hash.equals(MacStore.getLastClipHash(getApplicationContext()))) return;
                            MacStore.setLastClipHash(getApplicationContext(), hash);
                            SyncClient.PushSummary s = SyncClient.pushBytesToOnlineMacs(
                                    getApplicationContext(), bytes, finalMime, fileName, "剪贴板");
                            recordSuccess(s);
                        } catch (Throwable ignored) {
                            handler.post(() -> removeOverlayView(probe));
                        }
                    });
                    handler.postDelayed(() -> removeOverlayView(probe), 450L);
                    return;
                }
            }

            CharSequence cs = item.coerceToText(this);
            String text = cs != null ? cs.toString() : "";
            removeOverlayView(probe);
            if (text.trim().isEmpty()) return;

            final String payload = text;
            pool.execute(() -> {
                try {
                    String hash = sha256Hex(payload.getBytes(StandardCharsets.UTF_8));
                    if (hash.equals(MacStore.getLastClipHash(getApplicationContext()))
                            || hash.equals(MacStore.getLastPulledHash(getApplicationContext()))) {
                        return;
                    }
                    MacStore.setLastClipHash(getApplicationContext(), hash);
                    SyncClient.PushSummary s = SyncClient.pushTextToOnlineMacs(
                            getApplicationContext(), payload, "剪贴板");
                    recordSuccess(s);
                } catch (Throwable ignored) {
                }
            });
        } catch (Throwable ignored) {
            removeOverlayView(probe);
        }
    }

    private void removeOverlayView(View target) {
        if (target == null) return;
        if (activeOverlayView == target) {
            activeOverlayView = null;
        }
        try {
            WindowManager wm = (WindowManager) getSystemService(WINDOW_SERVICE);
            if (wm != null && target.isAttachedToWindow()) {
                wm.removeView(target);
            }
        } catch (Exception ignored) {
        }
    }

    private void removeOverlaySafe() {
        View v = activeOverlayView;
        activeOverlayView = null;
        if (v == null) return;
        try {
            WindowManager wm = (WindowManager) getSystemService(WINDOW_SERVICE);
            if (wm != null && v.isAttachedToWindow()) {
                wm.removeView(v);
            }
        } catch (Exception ignored) {
        }
    }

    private void fallbackLaunchActivity() {
        try {
            Intent i = new Intent(this, ClipGrabActivity.class);
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK
                    | Intent.FLAG_ACTIVITY_NO_ANIMATION
                    | Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS);
            startActivity(i);
        } catch (Exception ignored) {
        }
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

    private String findCopyClickLabel(AccessibilityEvent event) {
        String cd = matchCopyLabel(event.getContentDescription());
        if (cd != null) return cd;
        List<CharSequence> texts = event.getText();
        if (texts != null) {
            for (CharSequence cs : texts) {
                String m = matchCopyLabel(cs);
                if (m != null) return m;
            }
        }
        AccessibilityNodeInfo src = event.getSource();
        if (src != null) {
            try {
                String m = findNodeCopyLabel(src, 0);
                if (m != null) return m;
                AccessibilityNodeInfo parent = src.getParent();
                if (parent != null) {
                    try {
                        String pm = matchCopyLabel(parent.getText());
                        if (pm != null) return pm;
                        String pd = matchCopyLabel(parent.getContentDescription());
                        if (pd != null) return pd;
                    } finally {
                        parent.recycle();
                    }
                }
            } finally {
                src.recycle();
            }
        }
        return null;
    }

    private String findNodeCopyLabel(AccessibilityNodeInfo node, int depth) {
        if (node == null || depth > 2) return null;
        String t = matchCopyLabel(node.getText());
        if (t != null) return t;
        String d = matchCopyLabel(node.getContentDescription());
        if (d != null) return d;
        int count = Math.min(node.getChildCount(), 6);
        for (int i = 0; i < count; i++) {
            AccessibilityNodeInfo child = node.getChild(i);
            if (child != null) {
                try {
                    String cm = findNodeCopyLabel(child, depth + 1);
                    if (cm != null) return cm;
                } finally {
                    child.recycle();
                }
            }
        }
        return null;
    }

    private String matchCopyLabel(CharSequence cs) {
        if (cs == null) return null;
        String s = cs.toString().trim();
        if (s.isEmpty() || s.length() > 14) return null;
        String lower = s.toLowerCase(Locale.ROOT);
        if (lower.equals("复制") || lower.equals("拷贝") || lower.equals("剪切")
                || lower.equals("复制到剪贴板") || lower.equals("复制到粘贴板")
                || lower.equals("复制链接") || lower.equals("复制全文")
                || lower.equals("复制口令") || lower.equals("复制文本")
                || lower.equals("copy") || lower.equals("cut")
                || lower.equals("copy link") || lower.equals("copy text")
                || lower.equals("copy image") || lower.equals("copy to clipboard")) {
            return s;
        }
        if (s.length() <= 10 && (lower.startsWith("复制") || lower.startsWith("拷贝") || lower.startsWith("copy "))) {
            return s;
        }
        return null;
    }

    private String findCopyToastText(AccessibilityEvent event) {
        List<CharSequence> texts = event.getText();
        if (texts == null || texts.isEmpty()) return null;
        StringBuilder sb = new StringBuilder();
        for (CharSequence cs : texts) {
            if (cs != null) sb.append(cs);
        }
        String s = sb.toString().trim();
        if (s.isEmpty() || s.length() > 40) return null;
        String lower = s.toLowerCase(Locale.ROOT);
        if (lower.contains("已复制") || lower.contains("复制成功") || lower.contains("拷贝成功")
                || lower.contains("已剪切") || lower.contains("复制到剪贴板") || lower.contains("剪贴板")
                || lower.contains("copied") || lower.contains("clipboard")) {
            return s;
        }
        return null;
    }
}
