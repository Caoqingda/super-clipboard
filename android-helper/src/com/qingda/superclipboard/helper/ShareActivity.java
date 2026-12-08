package com.qingda.superclipboard.helper;

import android.app.Activity;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.OpenableColumns;
import android.widget.Toast;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.Executors;

public final class ShareActivity extends Activity {
    private static final int MAX_BYTES = 45 * 1024 * 1024;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        Intent intent = getIntent();
        if (intent == null) {
            finish();
            return;
        }
        String action = intent.getAction();
        String type = intent.getType() != null ? intent.getType() : "*/*";

        Executors.newSingleThreadExecutor().execute(() -> {
            List<String> targets = new ArrayList<>();
            String err = "";
            try {
                if (Intent.ACTION_SEND.equals(action)) {
                    Uri stream = getParcelableUri(intent, Intent.EXTRA_STREAM);
                    String sharedText = intent.getStringExtra(Intent.EXTRA_TEXT);
                    if (stream != null) {
                        byte[] data = readUri(stream);
                        if (data != null && data.length > 0) {
                            String mime = getContentResolver().getType(stream);
                            if (mime == null || mime.isEmpty()) mime = type;
                            String tag = mime.startsWith("image/") ? "相册" : "分享";
                            SyncClient.PushSummary s = SyncClient.pushBytesToOnlineMacs(this, data, mime, queryFileName(stream), tag);
                            targets.addAll(s.succeededNames);
                            err = s.firstError;
                        }
                    } else if (sharedText != null && !sharedText.trim().isEmpty()) {
                        SyncClient.PushSummary s = SyncClient.pushTextToOnlineMacs(this, sharedText, "分享");
                        targets.addAll(s.succeededNames);
                        err = s.firstError;
                    }
                } else if (Intent.ACTION_SEND_MULTIPLE.equals(action)) {
                    List<Uri> uris = getParcelableUriList(intent, Intent.EXTRA_STREAM);
                    if (uris != null) {
                        for (Uri u : uris) {
                            byte[] data = readUri(u);
                            if (data == null || data.length == 0) continue;
                            String mime = getContentResolver().getType(u);
                            if (mime == null || mime.isEmpty()) mime = "image/png";
                            SyncClient.PushSummary s = SyncClient.pushBytesToOnlineMacs(this, data, mime, queryFileName(u), "相册");
                            for (String n : s.succeededNames) {
                                if (!targets.contains(n)) targets.add(n);
                            }
                            if (err.isEmpty()) err = s.firstError;
                        }
                    }
                }
            } catch (Exception e) {
                err = e.getMessage() != null ? e.getMessage() : "同步失败";
            }

            final String toastMsg = !targets.isEmpty()
                    ? "✅ 已同步到 " + String.join("、", targets)
                    : (err.isEmpty() ? "❌ 当前 Wi-Fi 未检测到在线电脑" : "❌ " + err);
            runOnUiThread(() -> {
                Toast.makeText(getApplicationContext(), toastMsg, Toast.LENGTH_SHORT).show();
                finish();
            });
        });
    }

    @SuppressWarnings("deprecation")
    private Uri getParcelableUri(Intent i, String key) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return i.getParcelableExtra(key, Uri.class);
        }
        return i.getParcelableExtra(key);
    }

    @SuppressWarnings("deprecation")
    private List<Uri> getParcelableUriList(Intent i, String key) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return i.getParcelableArrayListExtra(key, Uri.class);
        }
        return i.getParcelableArrayListExtra(key);
    }

    private byte[] readUri(Uri uri) {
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

    private String queryFileName(Uri uri) {
        try (Cursor c = getContentResolver().query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                String n = c.getString(0);
                if (n != null && !n.isEmpty()) return n;
            }
        } catch (Exception ignored) {
        }
        return "shared-file";
    }
}
