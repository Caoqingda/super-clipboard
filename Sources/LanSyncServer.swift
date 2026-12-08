import AppKit
import CryptoKit
import Darwin
import ImageIO
import Network
import SwiftUI

struct LanSyncEvent: Identifiable {
    let id = UUID()
    let time: Date
    let message: String
}

final class LanSyncManager: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var phoneToMac = true
    @Published private(set) var macToPhone = false
    @Published private(set) var activePort: UInt16 = 21980
    @Published private(set) var lanIP = ""
    @Published private(set) var lastError = ""
    @Published private(set) var recentEvents: [LanSyncEvent] = []
    @Published private(set) var peers: [LanSyncPeer] = []
    @Published private(set) var onlinePeerCount = 0

    private let db: DatabaseManager
    private let settings: AppSettings
    private let queue = DispatchQueue(label: "clipboard.lansync", qos: .userInitiated)
    private let peersLock = NSLock()
    private var peerMap: [String: LanSyncPeer] = [:]
    private var peerOnlineAt: [String: Date] = [:]
    private var revokedPeerIds: Set<String> = []
    private var globalPhoneToMac = true
    private var globalMacToPhone = false
    private var presenceTimer: Timer?
    private var listener: NWListener?
    private let maxBodyBytes = 50 * 1024 * 1024
    private let idleConnectionTimeoutSeconds: Int = 15
    private var recentPushHashes: [String: Date] = [:]

    init(db: DatabaseManager, settings: AppSettings, autoStart: Bool = true) {
        self.db = db
        self.settings = settings
        ensureTokenExists()
        ensureDeviceIdExists()
        refreshNetworkIP()
        activePort = settings.value.lanSyncPort
        // Drop legacy web-page ghost peers created before X-Peer-Silent
        let filteredPeers = settings.value.lanSyncPeers.filter { !$0.id.hasPrefix("web-") }
        var effectivePhoneToMac = settings.value.lanSyncPhoneToMac
        var effectiveMacToPhone = settings.value.lanSyncMacToPhone
        // Migrate existing per-peer macToPhone opt-ins so enabling global gating doesn't silently break prior bindings
        var needsSettingsSave = filteredPeers.count != settings.value.lanSyncPeers.count
        if !effectiveMacToPhone && filteredPeers.contains(where: { $0.macToPhone }) {
            effectiveMacToPhone = true
            needsSettingsSave = true
        }
        if !effectivePhoneToMac && filteredPeers.isEmpty {
            effectivePhoneToMac = settings.value.lanSyncPhoneToMac
        }
        phoneToMac = effectivePhoneToMac
        macToPhone = effectiveMacToPhone
        globalPhoneToMac = effectivePhoneToMac
        globalMacToPhone = effectiveMacToPhone
        peers = filteredPeers
        for peer in filteredPeers {
            peerMap[peer.id] = peer
        }
        revokedPeerIds = Set(settings.value.lanSyncRevokedPeerIds)
        if needsSettingsSave {
            var p = settings.value
            p.lanSyncPeers = filteredPeers
            p.lanSyncMacToPhone = effectiveMacToPhone
            settings.value = p
        }
        if autoStart && settings.value.lanSyncEnabled {
            start()
        }
    }

    var token: String {
        ensureTokenExists()
        return settings.value.lanSyncToken
    }

    var deviceId: String {
        ensureDeviceIdExists()
        return settings.value.lanSyncDeviceId
    }

    var deviceName: String {
        let n = (Host.current().localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? "Mac" : n
    }

    var pairURL: String? {
        guard !lanIP.isEmpty else { return nil }
        return "http://\(lanIP):\(activePort)/?token=\(token)"
    }

    var pushAPIURL: String? {
        guard !lanIP.isEmpty else { return nil }
        return "http://\(lanIP):\(activePort)/api/push?token=\(token)"
    }

    func ensureTokenExists() {
        if settings.value.lanSyncToken.count >= 16 { return }
        var p = settings.value
        p.lanSyncToken = Self.generateToken()
        settings.value = p
    }

    func ensureDeviceIdExists() {
        if settings.value.lanSyncDeviceId.count >= 12 { return }
        var p = settings.value
        p.lanSyncDeviceId = String(Self.generateToken().prefix(16))
        settings.value = p
    }

    func regenerateToken() {
        peersLock.lock()
        peerMap.removeAll()
        peerOnlineAt.removeAll()
        revokedPeerIds.removeAll()
        peersLock.unlock()
        var p = settings.value
        p.lanSyncToken = Self.generateToken()
        p.lanSyncPeers = []
        p.lanSyncRevokedPeerIds = []
        settings.value = p
        peers = []
        onlinePeerCount = 0
        recordEvent("已重置配对密钥，旧设备需重新配对")
        objectWillChange.send()
    }

    func refreshNetworkIP() {
        let ip = Self.detectLanIPv4() ?? ""
        if Thread.isMainThread {
            lanIP = ip
        } else {
            DispatchQueue.main.async { self.lanIP = ip }
        }
    }

    func setEnabled(_ enabled: Bool) {
        if settings.value.lanSyncEnabled != enabled {
            var p = settings.value
            p.lanSyncEnabled = enabled
            settings.value = p
        }
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func setPhoneToMac(_ enabled: Bool) {
        peersLock.lock()
        globalPhoneToMac = enabled
        peersLock.unlock()
        let apply = {
            self.phoneToMac = enabled
            if self.settings.value.lanSyncPhoneToMac != enabled {
                var p = self.settings.value
                p.lanSyncPhoneToMac = enabled
                self.settings.value = p
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    func setMacToPhone(_ enabled: Bool) {
        peersLock.lock()
        globalMacToPhone = enabled
        peersLock.unlock()
        let apply = {
            self.macToPhone = enabled
            if self.settings.value.lanSyncMacToPhone != enabled {
                var p = self.settings.value
                p.lanSyncMacToPhone = enabled
                self.settings.value = p
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    func effectivePermissions(for peer: LanSyncPeer) -> (phoneToMac: Bool, macToPhone: Bool) {
        peersLock.lock()
        let gP2M = globalPhoneToMac
        let gM2P = globalMacToPhone
        peersLock.unlock()
        return (gP2M && peer.phoneToMac, gM2P && peer.macToPhone)
    }

    func isPeerOnline(_ id: String) -> Bool {
        peersLock.lock()
        let seen = peerOnlineAt[id]
        peersLock.unlock()
        guard let seen else { return false }
        return Date().timeIntervalSince(seen) < 75
    }

    func setPeerPhoneToMac(_ id: String, enabled: Bool) {
        if enabled {
            setPhoneToMac(true)
        }
        updatePeer(id) { $0.phoneToMac = enabled }
    }

    func setPeerMacToPhone(_ id: String, enabled: Bool) {
        if enabled {
            setMacToPhone(true)
        }
        updatePeer(id) { $0.macToPhone = enabled }
    }

    func renamePeer(_ id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updatePeer(id) { $0.name = String(trimmed.prefix(24)) }
    }

    func removePeer(_ id: String) {
        disconnectPeer(id)
    }

    func disconnectPeer(_ id: String) {
        peersLock.lock()
        peerMap.removeValue(forKey: id)
        peerOnlineAt.removeValue(forKey: id)
        revokedPeerIds.insert(id)
        let sorted = Self.sortedPeers(Array(peerMap.values))
        let revoked = Array(revokedPeerIds)
        peersLock.unlock()
        persistPeers(sorted, revoked: revoked)
        refreshOnlinePeerCount()
    }

    private func updatePeer(_ id: String, mutate: (inout LanSyncPeer) -> Void) {
        peersLock.lock()
        guard var peer = peerMap[id] else {
            peersLock.unlock()
            return
        }
        mutate(&peer)
        peerMap[id] = peer
        let sorted = Self.sortedPeers(Array(peerMap.values))
        let revoked = Array(revokedPeerIds)
        peersLock.unlock()
        persistPeers(sorted, revoked: revoked)
    }

    private func persistPeers(_ list: [LanSyncPeer], revoked: [String]? = nil) {
        let apply = {
            self.peers = list
            var p = self.settings.value
            var changed = false
            if p.lanSyncPeers != list {
                p.lanSyncPeers = list
                changed = true
            }
            if let revoked, Set(p.lanSyncRevokedPeerIds) != Set(revoked) {
                p.lanSyncRevokedPeerIds = revoked
                changed = true
            }
            if changed {
                self.settings.value = p
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private static func sortedPeers(_ list: [LanSyncPeer]) -> [LanSyncPeer] {
        list.sorted { a, b in
            if a.lastSeen != b.lastSeen { return a.lastSeen > b.lastSeen }
            return a.name < b.name
        }
    }

    private func resolvePeer(_ req: LanSyncHTTPRequest) -> LanSyncPeer? {
        let rawId = (req.headers["x-device-id"] ?? req.query["did"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let peerId = rawId.isEmpty ? "ip-\(req.remoteIP)" : String(rawId.prefix(48))
        let isRebind = req.query["rebind"] == "1"
        let incomingName = senderLabel(req)
        let now = Date()

        peersLock.lock()
        if revokedPeerIds.contains(peerId) {
            if isRebind {
                revokedPeerIds.remove(peerId)
            } else {
                peersLock.unlock()
                return nil
            }
        }
        var shouldPublish = false
        var shouldPersist = isRebind
        var peer: LanSyncPeer
        if var existing = peerMap[peerId] {
            let prevSeen = peerOnlineAt[peerId]
            peerOnlineAt[peerId] = now
            if (existing.name == "手机" || existing.name == "手机网页" || existing.name == "Android")
                && incomingName != "手机" && incomingName != existing.name
            {
                existing.name = incomingName
                shouldPersist = true
            }
            if now.timeIntervalSince(existing.lastSeen) > 15 {
                existing.lastSeen = now
                shouldPersist = true
            }
            if prevSeen == nil || now.timeIntervalSince(prevSeen!) > 15 {
                shouldPublish = true
            }
            peerMap[peerId] = existing
            peer = existing
        } else {
            peer = LanSyncPeer(
                id: peerId,
                name: incomingName,
                phoneToMac: true,
                macToPhone: false,
                lastSeen: now
            )
            peerMap[peerId] = peer
            peerOnlineAt[peerId] = now
            shouldPersist = true
            shouldPublish = true
        }
        let sorted = (shouldPersist || shouldPublish) ? Self.sortedPeers(Array(peerMap.values)) : []
        let revoked = shouldPersist ? Array(revokedPeerIds) : nil
        peersLock.unlock()

        if shouldPersist {
            persistPeers(sorted, revoked: revoked)
        } else if shouldPublish {
            DispatchQueue.main.async { self.peers = sorted }
        }
        refreshOnlinePeerCount()
        return peer
    }

    func toggle() {
        setEnabled(!isRunning)
    }

    func start() {
        ensureTokenExists()
        refreshNetworkIP()
        stopListenerOnly()
        let basePort = settings.value.lanSyncPort
        tryBind(port: basePort, remainingRetries: 10)
    }

    func stop() {
        stopListenerOnly()
        DispatchQueue.main.async {
            self.presenceTimer?.invalidate()
            self.presenceTimer = nil
            self.isRunning = false
            self.onlinePeerCount = 0
            self.lastError = ""
            AppDelegate.shared.updateStatusIndicator()
        }
    }

    private func startPresenceTimer() {
        DispatchQueue.main.async {
            self.presenceTimer?.invalidate()
            self.presenceTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
                self?.refreshOnlinePeerCount()
            }
            self.refreshOnlinePeerCount()
        }
    }

    private func refreshOnlinePeerCount() {
        let now = Date()
        peersLock.lock()
        let count = peerMap.keys.reduce(0) { acc, id in
            guard let seen = peerOnlineAt[id], now.timeIntervalSince(seen) < 75 else { return acc }
            return acc + 1
        }
        peersLock.unlock()
        let apply = {
            if self.onlinePeerCount != count {
                self.onlinePeerCount = count
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func stopListenerOnly() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
    }

    private func tryBind(port: UInt16, remainingRetries: Int) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            DispatchQueue.main.async {
                self.isRunning = false
                self.lastError = "端口无效"
            }
            return
        }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: nwPort)
            var txt = NWTXTRecord()
            txt["id"] = deviceId
            txt["name"] = String(deviceName.prefix(48))
            newListener.service = NWListener.Service(
                name: "sc-\(deviceId.prefix(8))",
                type: "_superclip._tcp",
                txtRecord: txt
            )
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    DispatchQueue.main.async {
                        self.activePort = port
                        self.isRunning = true
                        self.lastError = ""
                        self.refreshNetworkIP()
                        self.startPresenceTimer()
                        AppDelegate.shared.updateStatusIndicator()
                    }
                case .failed(let error):
                    newListener.cancel()
                    if remainingRetries > 0, port < 65500 {
                        self.tryBind(port: port + 1, remainingRetries: remainingRetries - 1)
                    } else {
                        DispatchQueue.main.async {
                            self.isRunning = false
                            self.lastError = "启动失败：\(error.localizedDescription)"
                            AppDelegate.shared.updateStatusIndicator()
                        }
                    }
                case .cancelled:
                    DispatchQueue.main.async {
                        if self.listener === newListener {
                            self.isRunning = false
                            AppDelegate.shared.updateStatusIndicator()
                        }
                    }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener = newListener
            newListener.start(queue: queue)
        } catch {
            if remainingRetries > 0, port < 65500 {
                tryBind(port: port + 1, remainingRetries: remainingRetries - 1)
            } else {
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.lastError = "监听失败：\(error.localizedDescription)"
                    AppDelegate.shared.updateStatusIndicator()
                }
            }
        }
    }

    private func recordEvent(_ message: String) {
        DispatchQueue.main.async {
            self.recentEvents.insert(LanSyncEvent(time: Date(), message: message), at: 0)
            if self.recentEvents.count > 8 {
                self.recentEvents = Array(self.recentEvents.prefix(8))
            }
        }
    }

    // MARK: - HTTP Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        let remoteIP = Self.endpointHost(connection.endpoint)
        var buffer = Data()
        var closed = false

        let timeoutTimer = DispatchSource.makeTimerSource(queue: queue)
        func armTimeout() {
            timeoutTimer.schedule(deadline: .now() + .seconds(idleConnectionTimeoutSeconds))
        }
        func finishTimer() {
            guard !closed else { return }
            closed = true
            timeoutTimer.cancel()
        }
        timeoutTimer.setEventHandler {
            guard !closed else { return }
            closed = true
            timeoutTimer.cancel()
            connection.cancel()
        }
        armTimeout()
        timeoutTimer.resume()

        func receiveNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self, !closed else {
                    finishTimer()
                    connection.cancel()
                    return
                }
                if let data, !data.isEmpty {
                    armTimeout()
                    buffer.append(data)
                }
                if buffer.count > self.maxBodyBytes + 65536 {
                    finishTimer()
                    self.sendResponse(
                        connection, status: 413, contentType: "application/json; charset=utf-8",
                        body: Data("{\"ok\":false,\"error\":\"内容超过 50MB 限制\"}".utf8))
                    return
                }
                switch LanSyncHTTPParser.parseFrame(buffer: buffer, maxBodyBytes: self.maxBodyBytes, remoteIP: remoteIP) {
                case .complete(let req):
                    finishTimer()
                    self.route(req, on: connection)
                    return
                case .payloadTooLarge:
                    finishTimer()
                    self.sendResponse(
                        connection, status: 413, contentType: "application/json; charset=utf-8",
                        body: Data("{\"ok\":false,\"error\":\"内容超过 50MB 限制\"}".utf8))
                    return
                case .badRequest:
                    finishTimer()
                    self.sendResponse(
                        connection, status: 400, contentType: "text/plain; charset=utf-8",
                        body: Data("Bad Request".utf8))
                    return
                case .incomplete:
                    if isComplete || error != nil {
                        finishTimer()
                        connection.cancel()
                        return
                    }
                    receiveNext()
                }
            }
        }
        receiveNext()
    }

    private func isAuthorized(_ req: LanSyncHTTPRequest) -> Bool {
        let expected = settings.value.lanSyncToken
        let provided = req.headers["x-sync-token"] ?? req.query["token"] ?? ""
        return LanSyncHTTPParser.constantTimeEqual(expected, provided)
    }

    private func route(_ req: LanSyncHTTPRequest, on connection: NWConnection) {
        if req.method == "OPTIONS" {
            sendResponse(connection, status: 204, contentType: "text/plain", body: Data())
            return
        }
        if req.method == "GET" && (req.path == "/" || req.path == "/index.html") {
            let html = LanSyncHTTPParser.mobileHTML(hostName: Host.current().localizedName ?? "Mac")
            sendResponse(connection, status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8))
            return
        }
        if req.method == "GET" && req.path == "/manifest.json" {
            let body = LanSyncHTTPParser.buildManifestJSON(token: req.query["token"])
            sendResponse(connection, status: 200, contentType: "application/manifest+json; charset=utf-8", body: body)
            return
        }
        if req.method == "GET" && req.path == "/icon.png" {
            sendResponse(connection, status: 200, contentType: "image/png", body: Self.appIconPNG())
            return
        }
        if req.method == "GET" && req.path == "/android-helper.apk" {
            handleServeAndroidAPK(on: connection)
            return
        }

        // All /api/* endpoints require valid token
        guard isAuthorized(req) else {
            sendJSON(connection, status: 401, object: ["ok": false, "error": "配对密钥无效或已重置，请重新扫码"])
            return
        }

        // Silent probe used by the QR landing page (and any legacy cached web-* tabs) so Chrome never registers a duplicate web peer
        if req.method == "GET" && (req.path == "/api/config" || req.path == "/api/ping")
            && (req.headers["x-peer-silent"] == "1" || (req.headers["x-device-id"] ?? "").hasPrefix("web-"))
        {
            let currentIP = Self.detectLanIPv4() ?? lanIP
            sendJSON(connection, status: 200, object: [
                "ok": true,
                "deviceId": deviceId,
                "host": deviceName,
                "ip": currentIP,
                "port": Int(activePort),
                "hasAndroidApk": Self.locateAndroidAPK() != nil,
            ])
            return
        }

        guard let peer = resolvePeer(req) else {
            sendJSON(connection, status: 403, object: [
                "ok": false,
                "revoked": true,
                "error": "已被电脑端断开连接，请重新扫码绑定",
            ])
            return
        }
        let perms = effectivePermissions(for: peer)
        let allowPhoneToMac = perms.phoneToMac
        let allowMacToPhone = perms.macToPhone

        if req.method == "GET" && (req.path == "/api/config" || req.path == "/api/ping") {
            let currentIP = Self.detectLanIPv4() ?? lanIP
            sendJSON(connection, status: 200, object: [
                "ok": true,
                "deviceId": deviceId,
                "host": deviceName,
                "ip": currentIP,
                "port": Int(activePort),
                "phoneToMac": allowPhoneToMac,
                "macToPhone": allowMacToPhone,
                "peerName": peer.name,
                "hasAndroidApk": Self.locateAndroidAPK() != nil,
            ])
            return
        }

        // Mac -> Phone endpoints (gated by global + per-phone macToPhone)
        if req.method == "GET" && (req.path == "/api/latest" || req.path == "/api/items"
            || req.path.hasPrefix("/api/image/") || req.path.hasPrefix("/api/thumb/")
            || req.path.hasPrefix("/api/file/"))
        {
            guard allowMacToPhone else {
                peersLock.lock()
                let globalAllowed = globalMacToPhone
                peersLock.unlock()
                let msg = globalAllowed ? "电脑端已暂停向「\(peer.name)」同步" : "电脑端已全局暂停「电脑 → 手机」同步"
                sendJSON(connection, status: 403, object: ["ok": false, "error": msg])
                return
            }
            if req.path == "/api/latest" {
                handleLatestItem(on: connection)
                return
            }
            if req.path == "/api/items" {
                handleListItems(req, on: connection)
                return
            }
            if req.path.hasPrefix("/api/image/"), let id = Int64(req.path.dropFirst("/api/image/".count)) {
                handleServeImage(id: id, thumbnail: false, on: connection)
                return
            }
            if req.path.hasPrefix("/api/thumb/"), let id = Int64(req.path.dropFirst("/api/thumb/".count)) {
                handleServeImage(id: id, thumbnail: true, on: connection)
                return
            }
            if req.path.hasPrefix("/api/file/"), let id = Int64(req.path.dropFirst("/api/file/".count)) {
                handleServeFile(id: id, on: connection)
                return
            }
        }

        // Phone -> Mac endpoints (gated by global + per-phone phoneToMac)
        if req.method == "POST" && (req.path == "/api/push" || req.path == "/api/push/text"
            || req.path == "/api/push/image" || req.path == "/api/push/file")
        {
            guard allowPhoneToMac else {
                peersLock.lock()
                let globalAllowed = globalPhoneToMac
                peersLock.unlock()
                let msg = globalAllowed ? "电脑端已暂停接收「\(peer.name)」同步" : "电脑端已全局暂停「手机 → 电脑」同步"
                sendJSON(connection, status: 403, object: ["ok": false, "error": msg])
                return
            }
            if req.path == "/api/push" {
                handleSmartPush(req, on: connection)
                return
            }
            if req.path == "/api/push/text" {
                handlePushText(req, on: connection)
                return
            }
            if req.path == "/api/push/image" {
                handlePushImage(req, on: connection)
                return
            }
            if req.path == "/api/push/file" {
                handlePushFile(req, on: connection)
                return
            }
        }

        sendJSON(connection, status: 404, object: ["ok": false, "error": "Not Found"])
    }

    // MARK: - API Handlers

    private func handleLatestItem(on connection: NWConnection) {
        do {
            guard let item = try db.fetch(query: "", category: .all, limit: 1, offset: 0).first else {
                sendJSON(connection, status: 200, object: ["ok": true, "item": NSNull()])
                return
            }
            var entry: [String: Any] = [
                "id": item.id,
                "hash": item.hash,
                "kind": item.kind.rawValue,
                "preview": item.preview,
                "time": Int64(item.time.timeIntervalSince1970 * 1000),
                "app": item.app,
                "bytes": item.bytes,
            ]
            if item.kind == .text, let full = try? db.payload(item.id).body {
                entry["body"] = full.count <= 80_000 ? full : String(full.prefix(80_000))
            }
            sendJSON(connection, status: 200, object: ["ok": true, "item": entry])
        } catch {
            sendJSON(connection, status: 500, object: ["ok": false, "error": error.localizedDescription])
        }
    }

    private func handleListItems(_ req: LanSyncHTTPRequest, on connection: NWConnection) {
        let filterKind = req.query["kind"] ?? "all"
        let category: Category
        switch filterKind {
        case "text": category = .kind(.text)
        case "image": category = .kind(.image)
        case "file": category = .kind(.file)
        default: category = .all
        }
        do {
            let rows = try db.fetch(query: "", category: category, limit: 20, offset: 0)
            let payloadItems: [[String: Any]] = rows.map { item in
                var entry: [String: Any] = [
                    "id": item.id,
                    "hash": item.hash,
                    "kind": item.kind.rawValue,
                    "preview": item.preview,
                    "time": Int64(item.time.timeIntervalSince1970 * 1000),
                    "app": item.app,
                    "note": item.note,
                    "bytes": item.bytes,
                    "width": item.width,
                    "height": item.height,
                ]
                if item.kind == .text, let full = try? db.payload(item.id).body {
                    entry["body"] = full.count <= 80_000 ? full : String(full.prefix(80_000))
                    entry["isUrl"] = full.webURL != nil
                }
                if item.kind == .file, let firstPath = item.firstFilePath {
                    entry["fileName"] = URL(fileURLWithPath: firstPath).lastPathComponent
                    entry["fileExists"] = FileManager.default.fileExists(atPath: firstPath)
                    entry["isImageFile"] = FilePreviewKind.isImageFile(path: firstPath)
                }
                return entry
            }
            sendJSON(connection, status: 200, object: ["ok": true, "items": payloadItems])
        } catch {
            sendJSON(connection, status: 500, object: ["ok": false, "error": error.localizedDescription])
        }
    }

    private func handleServeImage(id: Int64, thumbnail: Bool, on connection: NWConnection) {
        do {
            let p = try db.payload(id)
            let url: URL
            if p.kind == .image {
                url = db.imageURL(p.hash)
            } else if p.kind == .file, let first = p.files.first, FilePreviewKind.isImageFile(path: first) {
                url = URL(fileURLWithPath: first)
            } else {
                sendJSON(connection, status: 404, object: ["ok": false, "error": "非图片记录"])
                return
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                sendJSON(connection, status: 404, object: ["ok": false, "error": "图片不存在"])
                return
            }
            if thumbnail, let cg = DatabaseManager.scaled(url, limit: 480) {
                let rep = NSBitmapImageRep(cgImage: cg)
                if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) {
                    sendResponse(connection, status: 200, contentType: "image/jpeg", body: jpg)
                    return
                }
            }
            let data = try Data(contentsOf: url)
            let ext = url.pathExtension.lowercased()
            let mime = ext == "jpg" || ext == "jpeg" ? "image/jpeg" : (ext == "gif" ? "image/gif" : "image/png")
            sendResponse(connection, status: 200, contentType: mime, body: data)
        } catch {
            sendJSON(connection, status: 404, object: ["ok": false, "error": error.localizedDescription])
        }
    }

    private func handleServeFile(id: Int64, on connection: NWConnection) {
        do {
            let p = try db.payload(id)
            let url: URL
            if p.kind == .image {
                url = db.imageURL(p.hash)
            } else if p.kind == .file, let first = p.files.first {
                url = URL(fileURLWithPath: first)
            } else {
                sendJSON(connection, status: 404, object: ["ok": false, "error": "无文件"])
                return
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                sendJSON(connection, status: 404, object: ["ok": false, "error": "文件不存在"])
                return
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attrs[.size] as? Int, size > maxBodyBytes {
                sendJSON(connection, status: 413, object: ["ok": false, "error": "文件大于 50MB"])
                return
            }
            let data = try Data(contentsOf: url)
            let imgExt = url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased()
            let filename = p.kind == .image ? "clipboard-\(id).\(imgExt)" : url.lastPathComponent
            let encoded = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file"
            sendResponse(
                connection,
                status: 200,
                contentType: "application/octet-stream",
                body: data,
                extraHeaders: ["Content-Disposition": "attachment; filename=\"download\"; filename*=UTF-8''\(encoded)"]
            )
        } catch {
            sendJSON(connection, status: 404, object: ["ok": false, "error": error.localizedDescription])
        }
    }

    private static func locateAndroidAPK() -> URL? {
        if let res = Bundle.main.url(forResource: "SuperClipboardHelper", withExtension: "apk"),
            FileManager.default.fileExists(atPath: res.path)
        {
            return res
        }
        return nil
    }

    private func handleServeAndroidAPK(on connection: NWConnection) {
        guard let url = Self.locateAndroidAPK(), let data = try? Data(contentsOf: url) else {
            sendJSON(connection, status: 404, object: ["ok": false, "error": "暂未内置安卓助手 APK"])
            return
        }
        sendResponse(
            connection,
            status: 200,
            contentType: "application/vnd.android.package-archive",
            body: data,
            extraHeaders: [
                "Content-Disposition": "attachment; filename=\"SuperClipboardHelper.apk\"; filename*=UTF-8''%E8%B6%85%E7%BA%A7%E5%89%AA%E8%B4%B4%E6%9D%BF%E5%8A%A9%E6%89%8B.apk"
            ]
        )
    }

    private func senderLabel(_ req: LanSyncHTTPRequest) -> String {
        let rawId = (req.headers["x-device-id"] ?? req.query["did"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawId.isEmpty {
            peersLock.lock()
            let saved = peerMap[String(rawId.prefix(48))]?.name
            peersLock.unlock()
            if let saved, !saved.isEmpty, saved != "手机", saved != "手机网页", saved != "Android" {
                return saved
            }
        }
        if let raw = req.headers["x-device-name"]?.removingPercentEncoding {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return String(clean.prefix(24))
            }
        }
        return "手机"
    }

    private func isDuplicatePush(_ data: Data) -> Bool {
        let hash = ClipPayload.hex(SHA256.hash(data: data))
        let now = Date()
        recentPushHashes = recentPushHashes.filter { now.timeIntervalSince($0.value) < 5.0 }
        if recentPushHashes[hash] != nil {
            return true
        }
        recentPushHashes[hash] = now
        return false
    }

    private func handleSmartPush(_ req: LanSyncHTTPRequest, on connection: NWConnection) {
        let ct = (req.headers["content-type"] ?? "").lowercased()
        if ct.contains("multipart/form-data"),
            let part = LanSyncHTTPParser.extractMultipartPart(body: req.body, contentType: req.headers["content-type"] ?? "")
        {
            var mergedHeaders = req.headers
            if let partCT = part.contentType, !partCT.isEmpty {
                mergedHeaders["content-type"] = partCT
            }
            if let fn = part.fileName, !fn.isEmpty {
                mergedHeaders["x-file-name"] = fn.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fn
            }
            let synthetic = LanSyncHTTPRequest(
                method: req.method, path: req.path, query: req.query,
                headers: mergedHeaders, body: part.data, remoteIP: req.remoteIP
            )
            handleSmartPush(synthetic, on: connection)
            return
        }
        if ct.hasPrefix("image/") || LanSyncHTTPParser.looksLikeImageData(req.body) {
            handlePushImage(req, on: connection)
            return
        }
        if ct.contains("application/json"),
            let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]
        {
            if let imgB64 = (obj["image"] as? String) ?? (obj["imageBase64"] as? String),
                let decoded = LanSyncHTTPParser.decodeBase64Image(imgB64)
            {
                var headers = req.headers
                if let fn = obj["filename"] as? String, !fn.isEmpty {
                    headers["x-file-name"] = fn.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fn
                }
                let synthetic = LanSyncHTTPRequest(
                    method: req.method, path: req.path, query: req.query,
                    headers: headers, body: decoded, remoteIP: req.remoteIP
                )
                handlePushImage(synthetic, on: connection)
                return
            }
            if let text = (obj["text"] as? String) ?? (obj["content"] as? String) {
                let synthetic = LanSyncHTTPRequest(
                    method: req.method, path: req.path, query: req.query,
                    headers: req.headers, body: Data(text.utf8), remoteIP: req.remoteIP
                )
                handlePushText(synthetic, on: connection)
                return
            }
        }
        if !req.body.isEmpty, req.headers["x-file-name"] != nil, !ct.hasPrefix("text/") {
            handlePushFile(req, on: connection)
            return
        }
        handlePushText(req, on: connection)
    }

    private func itemSourceLabel(_ req: LanSyncHTTPRequest) -> String {
        let device = senderLabel(req)
        if let raw = req.headers["x-sync-source"]?.removingPercentEncoding {
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tag.isEmpty {
                return "\(device) · \(String(tag.prefix(12)))"
            }
        }
        return device
    }

    private func handlePushText(_ req: LanSyncHTTPRequest, on connection: NWConnection) {
        let text = String(decoding: req.body, as: UTF8.self)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendJSON(connection, status: 400, object: ["ok": false, "error": "内容为空"])
            return
        }
        if isDuplicatePush(req.body) {
            sendJSON(connection, status: 200, object: ["ok": true, "kind": "text", "duplicate": true])
            return
        }
        let sender = itemSourceLabel(req)
        DispatchQueue.main.async {
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            item.setString(sender, forType: ClipboardMonitor.remoteSourceType)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([item])
            let preview = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(26)
            HUD.shared.show("📱 已从「\(sender)」同步文字")
            self.recordEvent("同步文字「\(preview)」· \(sender)")
        }
        sendJSON(connection, status: 200, object: ["ok": true, "kind": "text"])
    }

    private func handlePushImage(_ req: LanSyncHTTPRequest, on connection: NWConnection) {
        guard !req.body.isEmpty,
            let src = CGImageSourceCreateWithData(req.body as CFData, nil),
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else {
            sendJSON(connection, status: 400, object: ["ok": false, "error": "图片数据无效"])
            return
        }
        if isDuplicatePush(req.body) {
            sendJSON(connection, status: 200, object: ["ok": true, "kind": "image", "duplicate": true])
            return
        }

        let prefs = settings.value
        let prepared = autoreleasepool {
            DatabaseManager.prepareImageForStorage(
                rawData: req.body,
                compress: prefs.compressImages,
                quality: prefs.imageCompressionQuality
            )
        }
        let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let hashSource = prepared.ext == "png" ? prepared.data : req.body
        let hash = ClipPayload.hex(SHA256.hash(data: hashSource))
        let rawName = req.headers["x-file-name"]?.removingPercentEncoding ?? "手机图片"
        let sender = itemSourceLabel(req)
        let payload = ClipPayload(
            hash: hash,
            kind: .image,
            body: "",
            app: sender,
            bundle: DatabaseManager.remoteBundleID,
            bytes: prepared.data.count,
            width: width,
            height: height
        )

        let fresh: Bool
        do {
            fresh = try db.capture(
                payload,
                png: prepared.data,
                recognizeText: prefs.ocr,
                compressImages: prefs.compressImages,
                compressionQuality: prefs.imageCompressionQuality
            )
        } catch {
            sendJSON(connection, status: 500, object: ["ok": false, "error": error.localizedDescription])
            return
        }

        // Prepare pasteboard representation without allocating an uncompressed NSImage TIFF buffer
        let pastePNG: Data? = autoreleasepool {
            if prepared.ext == "png" { return prepared.data }
            guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            return try? QRCodeHelper.png(cg)
        }

        DispatchQueue.main.async {
            let item = NSPasteboardItem()
            if prepared.ext == "jpg" {
                item.setData(prepared.data, forType: NSPasteboard.PasteboardType("public.jpeg"))
            }
            if let pastePNG {
                item.setData(pastePNG, forType: .png)
            }
            item.setString(sender, forType: ClipboardMonitor.remoteSourceType)
            _ = PasteEngine.write([item])
            AppDelegate.shared.changed()
            if fresh {
                AppDelegate.shared.enqueueImageRecognition(hash: hash, withOCR: prefs.ocr)
            }
            HUD.shared.show("📱 已从「\(sender)」同步图片")
            self.recordEvent("同步图片「\(rawName)」· \(sender)")
        }
        sendJSON(connection, status: 200, object: ["ok": true, "kind": "image"])
    }

    private func handlePushFile(_ req: LanSyncHTTPRequest, on connection: NWConnection) {
        guard !req.body.isEmpty else {
            sendJSON(connection, status: 400, object: ["ok": false, "error": "文件为空"])
            return
        }
        if isDuplicatePush(req.body) {
            sendJSON(connection, status: 200, object: ["ok": true, "kind": "file", "duplicate": true])
            return
        }
        let rawName = req.headers["x-file-name"]?.removingPercentEncoding ?? "phone-file.bin"
        let safeName = LanSyncHTTPParser.sanitizeFileName(rawName)
        let sender = itemSourceLabel(req)
        do {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads", isDirectory: true)
                .appendingPathComponent("超级剪贴板互传", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = Self.uniqueURL(in: dir, fileName: safeName)
            try req.body.write(to: dest, options: .atomic)
            DispatchQueue.main.async {
                let item = NSPasteboardItem()
                item.setString(dest.absoluteString, forType: .fileURL)
                item.setString(sender, forType: ClipboardMonitor.remoteSourceType)
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([item])
                HUD.shared.show("📱 已从「\(sender)」同步文件")
                self.recordEvent("同步文件「\(dest.lastPathComponent)」· \(sender)")
            }
            sendJSON(connection, status: 200, object: ["ok": true, "kind": "file", "fileName": dest.lastPathComponent])
        } catch {
            sendJSON(connection, status: 500, object: ["ok": false, "error": error.localizedDescription])
        }
    }

    // MARK: - HTTP Response Helpers

    private func sendJSON(_ connection: NWConnection, status: Int, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{\"ok\":false}".utf8)
        sendResponse(connection, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func sendResponse(
        _ connection: NWConnection,
        status: Int,
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:]
    ) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 204: reason = "No Content"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 413: reason = "Payload Too Large"
        default: reason = "Internal Server Error"
        }
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"
        var response = Data(header.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Utilities

    private static func generateToken() -> String {
        let key = SymmetricKey(size: .bits128)
        return key.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    private static func endpointHost(_ endpoint: NWEndpoint) -> String {
        if case .hostPort(let host, _) = endpoint {
            return "\(host)".components(separatedBy: "%").first ?? "\(host)"
        }
        return "手机"
    }

    private static func uniqueURL(in dir: URL, fileName: String) -> URL {
        var candidate = dir.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        for i in 1...999 {
            let nextName = ext.isEmpty ? "\(stem)-\(i)" : "\(stem)-\(i).\(ext)"
            candidate = dir.appendingPathComponent(nextName)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return dir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(fileName)")
    }

    private static func detectLanIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var candidates: [(String, String)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !ip.hasPrefix("169.254.") {
                        candidates.append((name, ip))
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        if let en0 = candidates.first(where: { $0.0 == "en0" }) { return en0.1 }
        if let en = candidates.first(where: { $0.0.hasPrefix("en") }) { return en.1 }
        return candidates.first?.1
    }

    private static func appIconPNG() -> Data {
        let size = NSSize(width: 192, height: 192)
        let img = NSImage(size: size)
        img.lockFocus()
        let icon = NSApp.applicationIconImage ?? NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        icon?.draw(in: NSRect(origin: .zero, size: size))
        img.unlockFocus()
        guard let tiff = img.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:])
        else { return Data() }
        return png
    }
}
