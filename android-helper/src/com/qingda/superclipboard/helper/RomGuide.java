package com.qingda.superclipboard.helper;

import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;
import java.util.Locale;

public final class RomGuide {
    public enum Brand {
        XIAOMI,
        OPPO,
        VIVO,
        HUAWEI,
        HONOR,
        SAMSUNG,
        MEIZU,
        GENERIC
    }

    public static Brand detect() {
        String raw = ((Build.MANUFACTURER != null ? Build.MANUFACTURER : "") + " "
                + (Build.BRAND != null ? Build.BRAND : "")).toLowerCase(Locale.ROOT);
        if (raw.contains("xiaomi") || raw.contains("redmi") || raw.contains("poco") || raw.contains("blackshark")) {
            return Brand.XIAOMI;
        }
        if (raw.contains("honor")) {
            return Brand.HONOR;
        }
        if (raw.contains("huawei")) {
            return Brand.HUAWEI;
        }
        if (raw.contains("oppo") || raw.contains("oneplus") || raw.contains("realme")) {
            return Brand.OPPO;
        }
        if (raw.contains("vivo") || raw.contains("iqoo")) {
            return Brand.VIVO;
        }
        if (raw.contains("samsung")) {
            return Brand.SAMSUNG;
        }
        if (raw.contains("meizu")) {
            return Brand.MEIZU;
        }
        return Brand.GENERIC;
    }

    public static String brandDisplayName(Brand b) {
        switch (b) {
            case XIAOMI: return "小米 / 红米";
            case OPPO: return "OPPO / 一加";
            case VIVO: return "vivo / iQOO";
            case HUAWEI: return "华为";
            case HONOR: return "荣耀";
            case SAMSUNG: return "三星";
            case MEIZU: return "魅族";
            default: return "Android";
        }
    }

    public static boolean needsAutostartStep(Brand b) {
        return b == Brand.XIAOMI || b == Brand.OPPO || b == Brand.VIVO
                || b == Brand.HUAWEI || b == Brand.HONOR || b == Brand.MEIZU;
    }

    public static boolean needsRestrictedSettingsTip() {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU;
    }

    public static String a11yPath(Brand b) {
        switch (b) {
            case HUAWEI:
            case HONOR:
                return "辅助功能 → 无障碍 → 已安装的服务 → 超级剪贴板自动复制同步";
            case VIVO:
                return "快捷与辅助 → 无障碍 → 已下载的应用 → 超级剪贴板自动复制同步";
            case SAMSUNG:
                return "辅助功能 → 已安装的应用程序 → 超级剪贴板自动复制同步";
            default:
                return "无障碍 → 已下载的应用 → 超级剪贴板自动复制同步";
        }
    }

    public static String restrictedSettingsTip(Brand b) {
        switch (b) {
            case XIAOMI:
                return "若无障碍开关呈灰色：先点「应用信息」→ 页面底部或右上角菜单 →「允许受限设置」，再回来开启";
            case HUAWEI:
            case HONOR:
                return "若无障碍开关无法打开：先点「应用信息」→ 右上角更多 →「允许受限设置」，再回来开启";
            default:
                return "Android 13+ 若无障碍开关灰色：先点「应用信息」→ 右上角更多(⋮) →「允许受限设置」，再回来开启";
        }
    }

    public static String batteryHint(Brand b) {
        switch (b) {
            case XIAOMI:
                return "省电策略设为「无限制」";
            case OPPO:
                return "耗电管理 → 开启「允许完全后台行为」";
            case VIVO:
                return "电池 → 后台耗电管理 → 允许「后台高耗电」";
            case HUAWEI:
            case HONOR:
                return "电池 → 应用启动管理 → 改为「手动管理」并允许后台活动";
            case SAMSUNG:
                return "电池 → 设为「不受限制」";
            default:
                return "电池优化设为「无限制」";
        }
    }

    public static String autostartButtonLabel(Brand b) {
        if (b == Brand.HUAWEI || b == Brand.HONOR) return "启动管理";
        if (b == Brand.MEIZU) return "后台管理";
        return "自启动设置";
    }

    public static String autostartHint(Brand b) {
        switch (b) {
            case XIAOMI:
                return "开启系统「自启动」（建议在多任务页下拉锁定卡片）";
            case OPPO:
                return "开启「允许自启动」（建议在多任务页锁定本应用）";
            case VIVO:
                return "开启「自启动」并允许后台高耗电";
            case HUAWEI:
            case HONOR:
                return "在「应用启动管理」关闭自动管理，开启自启动/关联启动/后台活动";
            case MEIZU:
                return "在「后台管理」设为「允许后台运行」";
            default:
                return "允许应用后台自启动";
        }
    }

    public static void openAppDetails(Context ctx) {
        try {
            Intent i = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:" + ctx.getPackageName()));
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            ctx.startActivity(i);
        } catch (Exception ignored) {
        }
    }

    public static void openAutostartSettings(Context ctx, Brand b) {
        String[][] targets;
        switch (b) {
            case XIAOMI:
                targets = new String[][]{
                        {"com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"}
                };
                break;
            case HUAWEI:
                targets = new String[][]{
                        {"com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"},
                        {"com.huawei.systemmanager", "com.huawei.systemmanager.optimize.process.ProtectActivity"}
                };
                break;
            case HONOR:
                targets = new String[][]{
                        {"com.hihonor.systemmanager", "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity"},
                        {"com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"}
                };
                break;
            case OPPO:
                targets = new String[][]{
                        {"com.oplus.safecenter", "com.oplus.safecenter.permission.startup.StartupAppListActivity"},
                        {"com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"},
                        {"com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"},
                        {"com.oppo.safe", "com.oppo.safe.permission.startup.StartupAppListActivity"}
                };
                break;
            case VIVO:
                targets = new String[][]{
                        {"com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager"},
                        {"com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"},
                        {"com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity"}
                };
                break;
            case MEIZU:
                targets = new String[][]{
                        {"com.meizu.safe", "com.meizu.safe.security.SHOW_APPSEC"}
                };
                break;
            default:
                targets = new String[0][0];
                break;
        }
        for (String[] t : targets) {
            try {
                Intent i = new Intent();
                i.setComponent(new ComponentName(t[0], t[1]));
                i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                ctx.startActivity(i);
                return;
            } catch (Exception ignored) {
            }
        }
        openAppDetails(ctx);
    }

    public static String buildFullGuide(
            Brand b,
            boolean a11yOk,
            boolean overlayOk,
            boolean mediaOk,
            boolean batteryOk,
            boolean autostartAck
    ) {
        StringBuilder sb = new StringBuilder();
        sb.append("当前识别机型：").append(brandDisplayName(b))
                .append("（Android ").append(Build.VERSION.RELEASE).append("）\n\n");

        sb.append(a11yOk ? "✅ " : "⬜ ").append("1. 无障碍服务（复制自动同步必需）\n")
                .append("   路径：").append(a11yPath(b)).append("\n");
        if (needsRestrictedSettingsTip()) {
            sb.append("   ⚠️ ").append(restrictedSettingsTip(b)).append("\n");
        }
        sb.append("\n");

        sb.append(overlayOk ? "✅ " : "⬜ ").append("2. 悬浮窗权限（后台静默读剪贴板必需）\n")
                .append("   开启「显示在其他应用上层」，仅在复制瞬间无感读取，不遮挡屏幕。\n\n");

        sb.append(mediaOk ? "✅ " : "⬜ ").append("3. 相册读取权限（截屏 / 保存图片同步）\n")
                .append("   请选择「全部允许」，否则新截屏无法自动识别。\n\n");

        sb.append(batteryOk ? "✅ " : "⬜ ").append("4. 后台电池保活\n")
                .append("   ").append(batteryHint(b)).append("\n");

        if (needsAutostartStep(b)) {
            sb.append("\n").append(autostartAck ? "✅ " : "⬜ ").append("5. 系统自启动与保活\n")
                    .append("   ").append(autostartHint(b)).append("\n");
        }
        return sb.toString().trim();
    }
}
