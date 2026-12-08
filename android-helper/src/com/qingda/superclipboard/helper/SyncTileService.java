package com.qingda.superclipboard.helper;

import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;

public final class SyncTileService extends TileService {

    public static void requestRefresh(Context ctx) {
        try {
            requestListeningState(ctx.getApplicationContext(),
                    new ComponentName(ctx.getApplicationContext(), SyncTileService.class));
        } catch (Exception ignored) {
        }
    }

    @Override
    public void onStartListening() {
        super.onStartListening();
        updateTile();
    }

    @Override
    public void onClick() {
        super.onClick();
        boolean currentlyOn = MacStore.isAnyAutoSyncEnabled(this);
        if (currentlyOn) {
            MacStore.setAutoClipboardEnabled(this, false);
            MacStore.setAutoScreenshotEnabled(this, false);
            MacStore.setSyncAllNewImagesEnabled(this, false);
            MacStore.setAutoCameraEnabled(this, false);
        } else {
            MacStore.setAutoClipboardEnabled(this, true);
            MacStore.setAutoScreenshotEnabled(this, true);
        }
        SyncForegroundService.syncServiceState(this);
        sendBroadcast(new Intent(SyncForegroundService.ACTION_BROADCAST_STATE).setPackage(getPackageName()));
        updateTile();
    }

    private void updateTile() {
        Tile tile = getQsTile();
        if (tile == null) return;
        boolean hasMac = !MacStore.list(this).isEmpty();
        boolean active = hasMac && MacStore.isAnyAutoSyncEnabled(this);
        tile.setLabel("跨端同步");
        tile.setState(active ? Tile.STATE_ACTIVE : Tile.STATE_INACTIVE);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.setSubtitle(active ? "已开启" : (hasMac ? "已暂停" : "未绑定"));
        }
        tile.updateTile();
    }
}
