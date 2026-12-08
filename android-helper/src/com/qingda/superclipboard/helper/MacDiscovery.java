package com.qingda.superclipboard.helper;

import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.nio.charset.StandardCharsets;
import java.util.Map;

public final class MacDiscovery {
    private static final String SERVICE_TYPE = "_superclip._tcp.";
    private final Context ctx;
    private final Runnable onUpdated;
    private NsdManager nsdManager;
    private NsdManager.DiscoveryListener discoveryListener;
    private boolean running = false;

    public MacDiscovery(Context ctx, Runnable onUpdated) {
        this.ctx = ctx.getApplicationContext();
        this.onUpdated = onUpdated;
    }

    public synchronized void start() {
        if (running) return;
        try {
            nsdManager = (NsdManager) ctx.getSystemService(Context.NSD_SERVICE);
            if (nsdManager == null) return;
            discoveryListener = new NsdManager.DiscoveryListener() {
                @Override
                public void onDiscoveryStarted(String regType) {}

                @Override
                public void onServiceFound(NsdServiceInfo service) {
                    if (service == null || service.getServiceName() == null) return;
                    if (!service.getServiceName().startsWith("sc-")) return;
                    resolveService(service);
                }

                @Override
                public void onServiceLost(NsdServiceInfo service) {}

                @Override
                public void onDiscoveryStopped(String serviceType) {
                    running = false;
                }

                @Override
                public void onStartDiscoveryFailed(String serviceType, int errorCode) {
                    running = false;
                }

                @Override
                public void onStopDiscoveryFailed(String serviceType, int errorCode) {
                    running = false;
                }
            };
            nsdManager.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener);
            running = true;
        } catch (Exception ignored) {
            running = false;
        }
    }

    @SuppressWarnings("deprecation")
    private void resolveService(NsdServiceInfo service) {
        try {
            nsdManager.resolveService(service, new NsdManager.ResolveListener() {
                @Override
                public void onResolveFailed(NsdServiceInfo serviceInfo, int errorCode) {}

                @Override
                public void onServiceResolved(NsdServiceInfo resolved) {
                    InetAddress addr = resolved.getHost();
                    if (!(addr instanceof Inet4Address)) return;
                    String ip = addr.getHostAddress();
                    int port = resolved.getPort();
                    String id = "";
                    String name = "";
                    Map<String, byte[]> attrs = resolved.getAttributes();
                    if (attrs != null) {
                        if (attrs.get("id") != null) id = new String(attrs.get("id"), StandardCharsets.UTF_8);
                        if (attrs.get("name") != null) name = new String(attrs.get("name"), StandardCharsets.UTF_8);
                    }
                    if (id.isEmpty()) {
                        String sn = resolved.getServiceName();
                        if (sn != null && sn.startsWith("sc-")) {
                            id = sn.substring(3);
                        }
                    }
                    if (!id.isEmpty() && ip != null && port > 0) {
                        MacStore.updateEndpointByIdPrefix(ctx, id, ip, port, name);
                        if (onUpdated != null) onUpdated.run();
                    }
                }
            });
        } catch (Exception ignored) {
        }
    }

    public synchronized void stop() {
        if (!running) return;
        running = false;
        try {
            if (nsdManager != null && discoveryListener != null) {
                nsdManager.stopServiceDiscovery(discoveryListener);
            }
        } catch (Exception ignored) {
        }
    }
}
