package com.qingda.superclipboard.helper;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.PowerManager;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;

public final class MainActivity extends Activity {
    private static final int REQ_PERMS = 1001;

    private LinearLayout macListContainer;
    private LinearLayout permBanner;
    private Switch clipSwitch;
    private Switch autoSwitch;
    private Switch allImagesSwitch;
    private Switch cameraSwitch;
    private TextView lastEventLabel;
    private final Map<String, SyncClient.ProbeResult> liveStatus = new ConcurrentHashMap<>();
    private MacDiscovery discovery;
    private boolean darkMode;

    private final BroadcastReceiver stateReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            runOnUiThread(() -> {
                clipSwitch.setChecked(MacStore.isAutoClipboardEnabled(MainActivity.this));
                autoSwitch.setChecked(MacStore.isAutoScreenshotEnabled(MainActivity.this));
                allImagesSwitch.setChecked(MacStore.isSyncAllNewImagesEnabled(MainActivity.this));
                cameraSwitch.setChecked(MacStore.isAutoCameraEnabled(MainActivity.this));
                refreshLastEvent();
                renderMacList();
            });
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        darkMode = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;
        setContentView(buildRootView());
        handleIncomingIntent(getIntent());
        discovery = new MacDiscovery(this, this::refreshOnlineStatus);
        SyncForegroundService.syncServiceState(this);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleIncomingIntent(intent);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(stateReceiver, new IntentFilter(SyncForegroundService.ACTION_BROADCAST_STATE), Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(stateReceiver, new IntentFilter(SyncForegroundService.ACTION_BROADCAST_STATE));
        }
        setSwitchSilently(clipSwitch, MacStore.isAutoClipboardEnabled(this));
        setSwitchSilently(autoSwitch, MacStore.isAutoScreenshotEnabled(this));
        setSwitchSilently(allImagesSwitch, MacStore.isSyncAllNewImagesEnabled(this));
        setSwitchSilently(cameraSwitch, MacStore.isAutoCameraEnabled(this));
        updatePermissionBanner();
        refreshLastEvent();
        renderMacList();
        SyncForegroundService.syncServiceState(this);
        if (discovery != null) discovery.start();
        refreshOnlineStatus();
    }

    @Override
    protected void onPause() {
        super.onPause();
        try {
            unregisterReceiver(stateReceiver);
        } catch (Exception ignored) {
        }
        if (discovery != null) discovery.stop();
    }

    private int dp(int v) {
        return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics()));
    }

    private int bgColor() { return darkMode ? Color.parseColor("#0F1218") : Color.parseColor("#F4F6F9"); }
    private int cardColor() { return darkMode ? Color.parseColor("#181C24") : Color.WHITE; }
    private int textColor() { return darkMode ? Color.parseColor("#F1F5F9") : Color.parseColor("#14171F"); }
    private int subColor() { return darkMode ? Color.parseColor("#94A3B8") : Color.parseColor("#647084"); }
    private int brandColor() { return darkMode ? Color.parseColor("#4C9AFF") : Color.parseColor("#1677FF"); }
    private int softBgColor() { return darkMode ? Color.parseColor("#1B283F") : Color.parseColor("#EDF4FF"); }
    private int borderColor() { return darkMode ? Color.parseColor("#272D3A") : Color.parseColor("#E6E9EF"); }

    private GradientDrawable roundedBg(int fill, int stroke, int radiusDp) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(fill);
        d.setCornerRadius(dp(radiusDp));
        if (stroke != 0) d.setStroke(dp(1), stroke);
        return d;
    }

    private View makeDivider() {
        View d = new View(this);
        d.setBackgroundColor(borderColor());
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(1));
        lp.topMargin = dp(10);
        lp.bottomMargin = dp(10);
        d.setLayoutParams(lp);
        return d;
    }

    private View buildRootView() {
        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(bgColor());
        scroll.setFillViewport(true);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(16), dp(44), dp(16), dp(28));
        scroll.addView(root, new ScrollView.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        TextView title = new TextView(this);
        title.setText("超级剪贴板");
        title.setTextSize(22);
        title.setTypeface(null, Typeface.BOLD);
        title.setTextColor(textColor());
        LinearLayout.LayoutParams titleLp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        titleLp.bottomMargin = dp(14);
        root.addView(title, titleLp);

        permBanner = new LinearLayout(this);
        permBanner.setOrientation(LinearLayout.VERTICAL);
        permBanner.setBackground(roundedBg(darkMode ? Color.parseColor("#2B2111") : Color.parseColor("#FFF7E6"),
                darkMode ? Color.parseColor("#593D14") : Color.parseColor("#FFD591"), 14));
        permBanner.setPadding(dp(14), dp(12), dp(14), dp(12));
        LinearLayout.LayoutParams permLp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        permLp.bottomMargin = dp(12);
        root.addView(permBanner, permLp);

        // Minimal switches card
        LinearLayout masterCard = makeCard();

        clipSwitch = addSwitchRow(masterCard, "复制自动同步", MacStore.isAutoClipboardEnabled(this), checked -> {
            MacStore.setAutoClipboardEnabled(this, checked);
            SyncForegroundService.syncServiceState(this);
            updatePermissionBanner();
        });
        masterCard.addView(makeDivider());

        autoSwitch = addSwitchRow(masterCard, "截屏自动同步", MacStore.isAutoScreenshotEnabled(this), checked -> {
            MacStore.setAutoScreenshotEnabled(this, checked);
            if (checked && !hasMediaPermission()) requestNeededPermissions();
            SyncForegroundService.syncServiceState(this);
            updatePermissionBanner();
        });
        masterCard.addView(makeDivider());

        allImagesSwitch = addSwitchRow(masterCard, "保存图片自动同步", MacStore.isSyncAllNewImagesEnabled(this), checked -> {
            MacStore.setSyncAllNewImagesEnabled(this, checked);
            if (checked && !hasMediaPermission()) requestNeededPermissions();
            SyncForegroundService.syncServiceState(this);
            updatePermissionBanner();
        });
        masterCard.addView(makeDivider());

        cameraSwitch = addSwitchRow(masterCard, "拍照自动同步", MacStore.isAutoCameraEnabled(this), checked -> {
            MacStore.setAutoCameraEnabled(this, checked);
            if (checked && !hasMediaPermission()) requestNeededPermissions();
            SyncForegroundService.syncServiceState(this);
            updatePermissionBanner();
        });

        lastEventLabel = new TextView(this);
        lastEventLabel.setTextSize(12);
        lastEventLabel.setTextColor(subColor());
        LinearLayout.LayoutParams evLp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        evLp.topMargin = dp(10);
        masterCard.addView(lastEventLabel, evLp);

        root.addView(masterCard);

        // Connected Macs header
        LinearLayout secHeader = new LinearLayout(this);
        secHeader.setOrientation(LinearLayout.HORIZONTAL);
        secHeader.setGravity(Gravity.CENTER_VERTICAL);
        LinearLayout.LayoutParams shLp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        shLp.topMargin = dp(14);
        shLp.bottomMargin = dp(8);

        TextView secTitle = new TextView(this);
        secTitle.setText("已连接电脑");
        secTitle.setTextSize(14);
        secTitle.setTypeface(null, Typeface.BOLD);
        secTitle.setTextColor(textColor());
        secHeader.addView(secTitle, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView refreshLink = new TextView(this);
        refreshLink.setText("刷新状态");
        refreshLink.setTextSize(13);
        refreshLink.setTextColor(brandColor());
        refreshLink.setPadding(dp(8), dp(4), dp(4), dp(4));
        refreshLink.setOnClickListener(v -> refreshOnlineStatus());
        secHeader.addView(refreshLink);
        root.addView(secHeader, shLp);

        macListContainer = new LinearLayout(this);
        macListContainer.setOrientation(LinearLayout.VERTICAL);
        root.addView(macListContainer, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        RomGuide.Brand brand = RomGuide.detect();
        TextView guideLink = new TextView(this);
        guideLink.setText("查看本机授权指引（" + RomGuide.brandDisplayName(brand) + "）");
        guideLink.setTextSize(12.5f);
        guideLink.setTextColor(subColor());
        guideLink.setGravity(Gravity.CENTER);
        guideLink.setPadding(dp(8), dp(14), dp(8), dp(8));
        guideLink.setOnClickListener(v -> showPermissionGuideDialog());
        root.addView(guideLink, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        return scroll;
    }

    private interface ToggleCallback {
        void onToggle(boolean checked);
    }

    private void setSwitchSilently(Switch sw, boolean checked) {
        sw.setTag(Boolean.TRUE);
        sw.setChecked(checked);
        sw.setTag(null);
    }

    private Switch addSwitchRow(LinearLayout parent, String label, boolean initial, ToggleCallback cb) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);

        TextView tv = new TextView(this);
        tv.setText(label);
        tv.setTextSize(15);
        tv.setTypeface(null, Typeface.BOLD);
        tv.setTextColor(textColor());
        row.addView(tv, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        Switch sw = new Switch(this);
        setSwitchSilently(sw, initial);
        // Programmatic updates setTag(TRUE); user taps/swipes always persist reliably
        sw.setOnCheckedChangeListener((btn, checked) -> {
            if (btn.getTag() == Boolean.TRUE) return;
            cb.onToggle(checked);
        });
        row.addView(sw);
        parent.addView(row);
        return sw;
    }

    private LinearLayout makeCard() {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(roundedBg(cardColor(), borderColor(), 16));
        card.setPadding(dp(14), dp(14), dp(14), dp(14));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.bottomMargin = dp(10);
        card.setLayoutParams(lp);
        return card;
    }

    private Button makeButton(String label, int bg, int fg) {
        Button b = new Button(this);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextSize(13f);
        b.setTextColor(fg);
        b.setBackground(roundedBg(bg, 0, 10));
        b.setPadding(dp(10), 0, dp(10), 0);
        b.setStateListAnimator(null);
        return b;
    }

    private void handleIncomingIntent(Intent intent) {
        if (intent == null || intent.getData() == null) return;
        Uri data = intent.getData();
        if (!"superclip".equalsIgnoreCase(data.getScheme())) return;
        MacStore.MacPeer peer = SyncClient.parsePairInput(data.toString());
        if (peer == null) return;
        bindAndVerifyPeer(peer);
    }

    private void bindAndVerifyPeer(MacStore.MacPeer peer) {
        MacStore.upsert(this, peer);
        renderMacList();
        SyncForegroundService.syncServiceState(this);
        Executors.newSingleThreadExecutor().execute(() -> {
            SyncClient.ProbeResult r = SyncClient.probe(this, peer, true);
            if (r.online) {
                MacStore.MacPeer updated = new MacStore.MacPeer(
                        (r.deviceId != null && !r.deviceId.isEmpty()) ? r.deviceId : peer.id,
                        (r.hostName != null && !r.hostName.isEmpty()) ? r.hostName : peer.name,
                        peer.host,
                        peer.port,
                        peer.token,
                        true
                );
                MacStore.upsert(this, updated);
                liveStatus.put(updated.id, r);
            } else {
                liveStatus.put(peer.id, r);
            }
            runOnUiThread(() -> {
                renderMacList();
                SyncForegroundService.syncServiceState(this);
                Toast.makeText(this, r.online
                        ? "已连接「" + (r.hostName.isEmpty() ? peer.name : r.hostName) + "」"
                        : "已保存「" + peer.name + "」", Toast.LENGTH_SHORT).show();
            });
        });
    }

    private void refreshOnlineStatus() {
        Executors.newSingleThreadExecutor().execute(() -> {
            Map<String, SyncClient.ProbeResult> map = SyncClient.probeAll(this);
            liveStatus.clear();
            liveStatus.putAll(map);
            runOnUiThread(this::renderMacList);
        });
    }

    private void refreshLastEvent() {
        String ev = MacStore.getLastEvent(this);
        if (ev == null || ev.isEmpty()) {
            lastEventLabel.setVisibility(View.GONE);
        } else {
            lastEventLabel.setVisibility(View.VISIBLE);
            lastEventLabel.setText("最近同步：" + ev);
        }
    }

    private void renderMacList() {
        macListContainer.removeAllViews();
        List<MacStore.MacPeer> peers = MacStore.list(this);
        if (peers.isEmpty()) {
            LinearLayout empty = makeCard();
            TextView tv = new TextView(this);
            tv.setText("暂无已连接电脑，请扫电脑端二维码绑定");
            tv.setTextSize(13);
            tv.setTextColor(subColor());
            empty.addView(tv);
            macListContainer.addView(empty);
            return;
        }
        for (MacStore.MacPeer peer : peers) {
            SyncClient.ProbeResult pr = liveStatus.get(peer.id);
            boolean online = pr != null && pr.online;
            boolean revoked = pr != null && pr.revoked;

            LinearLayout card = makeCard();
            LinearLayout row = new LinearLayout(this);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);

            int dotColor = online ? Color.parseColor("#16A34A")
                    : (revoked ? Color.parseColor("#DC2626") : Color.parseColor("#9CA3AF"));
            View dot = new View(this);
            dot.setBackground(roundedBg(dotColor, 0, 5));
            LinearLayout.LayoutParams dLp = new LinearLayout.LayoutParams(dp(9), dp(9));
            dLp.rightMargin = dp(10);
            row.addView(dot, dLp);

            LinearLayout info = new LinearLayout(this);
            info.setOrientation(LinearLayout.VERTICAL);
            TextView nameTv = new TextView(this);
            nameTv.setText(peer.name);
            nameTv.setTextSize(15);
            nameTv.setTypeface(null, Typeface.BOLD);
            nameTv.setTextColor(textColor());
            info.addView(nameTv);

            TextView metaTv = new TextView(this);
            String stateText = online ? ("在线 · " + peer.host)
                    : (revoked ? "电脑已断开，请重新扫码" : ("离线 · " + peer.host));
            metaTv.setText(stateText);
            metaTv.setTextSize(12);
            metaTv.setTextColor(online ? Color.parseColor("#16A34A")
                    : (revoked ? Color.parseColor("#DC2626") : subColor()));
            info.addView(metaTv);
            row.addView(info, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

            Switch sw = new Switch(this);
            setSwitchSilently(sw, peer.enabled);
            sw.setOnCheckedChangeListener((b, c) -> {
                if (b.getTag() == Boolean.TRUE) return;
                MacStore.setEnabled(this, peer.id, c);
            });
            row.addView(sw);

            TextView del = new TextView(this);
            del.setText("删除");
            del.setTextSize(12.5f);
            del.setTextColor(Color.parseColor("#DC2626"));
            del.setPadding(dp(10), dp(6), dp(4), dp(6));
            del.setOnClickListener(v -> new AlertDialog.Builder(this)
                    .setTitle("移除「" + peer.name + "」？")
                    .setPositiveButton("移除", (d, w) -> {
                        MacStore.remove(this, peer.id);
                        renderMacList();
                        SyncForegroundService.syncServiceState(this);
                    })
                    .setNegativeButton("取消", null)
                    .show());
            row.addView(del);

            card.addView(row);
            macListContainer.addView(card);
        }
    }

    private boolean hasMediaPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED;
        }
        return checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED;
    }

    private boolean isBatteryUnrestricted() {
        PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
        return pm == null || pm.isIgnoringBatteryOptimizations(getPackageName());
    }

    private boolean isAccessibilityEnabled() {
        try {
            String enabled = Settings.Secure.getString(getContentResolver(), Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES);
            if (enabled == null) return false;
            String expected = getPackageName() + "/" + ClipboardAccessibilityService.class.getName();
            String shortName = getPackageName() + "/." + ClipboardAccessibilityService.class.getSimpleName();
            return enabled.contains(expected) || enabled.contains(shortName);
        } catch (Exception ignored) {
            return false;
        }
    }

    private boolean canOverlay() {
        return Settings.canDrawOverlays(this);
    }

    private void showPermissionGuideDialog() {
        RomGuide.Brand brand = RomGuide.detect();
        String msg = RomGuide.buildFullGuide(
                brand,
                isAccessibilityEnabled(),
                canOverlay(),
                hasMediaPermission(),
                isBatteryUnrestricted(),
                MacStore.isAutostartAck(this)
        );
        new AlertDialog.Builder(this)
                .setTitle("本机授权指引")
                .setMessage(msg)
                .setPositiveButton("开启无障碍", (d, w) -> {
                    try {
                        startActivity(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS));
                    } catch (Exception ignored) {
                    }
                })
                .setNeutralButton("应用信息", (d, w) -> RomGuide.openAppDetails(this))
                .setNegativeButton("关闭", null)
                .show();
    }

    private void requestNeededPermissions() {
        List<String> req = new ArrayList<>();
        if (!hasMediaPermission()) {
            req.add(Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                    ? Manifest.permission.READ_MEDIA_IMAGES
                    : Manifest.permission.READ_EXTERNAL_STORAGE);
        }
        if (!req.isEmpty()) {
            requestPermissions(req.toArray(new String[0]), REQ_PERMS);
        }
    }

    private void updatePermissionBanner() {
        permBanner.removeAllViews();
        RomGuide.Brand brand = RomGuide.detect();
        boolean wantClip = MacStore.isAutoClipboardEnabled(this);
        boolean needA11y = wantClip && !isAccessibilityEnabled();
        boolean needOverlay = wantClip && !canOverlay();
        boolean needMedia = MacStore.isAnyMediaSyncEnabled(this) && !hasMediaPermission();
        boolean needBattery = !isBatteryUnrestricted();
        boolean needAutostart = RomGuide.needsAutostartStep(brand) && !MacStore.isAutostartAck(this);

        if (!needA11y && !needOverlay && !needMedia && !needBattery && !needAutostart) {
            permBanner.setVisibility(View.GONE);
            return;
        }
        permBanner.setVisibility(View.VISIBLE);
        TextView tv = new TextView(this);
        tv.setTextColor(darkMode ? Color.parseColor("#FDE68A") : Color.parseColor("#AD6800"));
        tv.setTextSize(12.5f);
        String deviceTag = (brand == RomGuide.Brand.GENERIC)
                ? ("Android " + Build.VERSION.RELEASE)
                : (RomGuide.brandDisplayName(brand) + " · Android " + Build.VERSION.RELEASE);
        StringBuilder sb = new StringBuilder("首次使用请完成授权（" + deviceTag + "）：");
        if (needA11y) {
            sb.append("\n• 开启「").append(RomGuide.a11yPath(brand)).append("」");
            if (RomGuide.needsRestrictedSettingsTip()) {
                sb.append("\n  ※ ").append(RomGuide.restrictedSettingsTip(brand));
            }
        }
        if (needOverlay) sb.append("\n• 允许「显示在其他应用上层」（后台无感读剪贴板必需）");
        if (needMedia) sb.append("\n• 允许读取照片（选全部允许）");
        if (needBattery) sb.append("\n• ").append(RomGuide.batteryHint(brand));
        if (needAutostart) sb.append("\n• ").append(RomGuide.autostartHint(brand));
        tv.setText(sb.toString());
        permBanner.addView(tv);

        List<Button> buttons = new ArrayList<>();
        if (needA11y) {
            Button b = makeButton("开启无障碍", brandColor(), Color.WHITE);
            b.setOnClickListener(v -> {
                try {
                    startActivity(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS));
                } catch (Exception ignored) {
                }
            });
            buttons.add(b);
            if (RomGuide.needsRestrictedSettingsTip()) {
                Button appInfoBtn = makeButton("应用信息", softBgColor(), brandColor());
                appInfoBtn.setOnClickListener(v -> RomGuide.openAppDetails(this));
                buttons.add(appInfoBtn);
            }
        }
        if (needOverlay) {
            Button b = makeButton("允许悬浮窗", buttons.isEmpty() ? brandColor() : softBgColor(),
                    buttons.isEmpty() ? Color.WHITE : brandColor());
            b.setOnClickListener(v -> {
                try {
                    startActivity(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:" + getPackageName())));
                } catch (Exception ignored) {
                }
            });
            buttons.add(b);
        }
        if (needMedia) {
            Button b = makeButton("授权相册", buttons.isEmpty() ? brandColor() : softBgColor(),
                    buttons.isEmpty() ? Color.WHITE : brandColor());
            b.setOnClickListener(v -> requestNeededPermissions());
            buttons.add(b);
        }
        if (needBattery) {
            Button b = makeButton("电池无限制", softBgColor(), brandColor());
            b.setOnClickListener(v -> {
                try {
                    startActivity(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                            Uri.parse("package:" + getPackageName())));
                } catch (Exception e) {
                    startActivity(new Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS));
                }
            });
            buttons.add(b);
        }
        if (needAutostart) {
            Button b = makeButton(RomGuide.autostartButtonLabel(brand), softBgColor(), brandColor());
            b.setOnClickListener(v -> {
                MacStore.setAutostartAck(this, true);
                RomGuide.openAutostartSettings(this, brand);
                updatePermissionBanner();
            });
            buttons.add(b);
        }

        // Lay out up to 2 buttons per row cleanly
        for (int i = 0; i < buttons.size(); i += 2) {
            LinearLayout row = new LinearLayout(this);
            row.setOrientation(LinearLayout.HORIZONTAL);
            LinearLayout.LayoutParams rlp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            rlp.topMargin = dp(8);
            Button first = buttons.get(i);
            LinearLayout.LayoutParams fLp = new LinearLayout.LayoutParams(0, dp(36), 1f);
            if (i + 1 < buttons.size()) fLp.rightMargin = dp(8);
            row.addView(first, fLp);
            if (i + 1 < buttons.size()) {
                row.addView(buttons.get(i + 1), new LinearLayout.LayoutParams(0, dp(36), 1f));
            }
            permBanner.addView(row, rlp);
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        updatePermissionBanner();
        SyncForegroundService.syncServiceState(this);
    }
}
