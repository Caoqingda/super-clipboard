import AppKit
import CryptoKit
import Darwin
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
    private var presenceTimer: Timer?
    private var listener: NWListener?
    private let maxBodyBytes = 50 * 1024 * 1024
    private var recentPushHashes: [String: Date] = [:]

    init(db: DatabaseManager, settings: AppSettings) {
        self.db = db
        self.settings = settings
        ensureTokenExists()
        ensureDeviceIdExists()
        refreshNetworkIP()
        activePort = settings.value.lanSyncPort
        phoneToMac = settings.value.lanSyncPhoneToMac
        macToPhone = settings.value.lanSyncMacToPhone
        // Drop legacy web-page ghost peers created before X-Peer-Silent
        let filteredPeers = settings.value.lanSyncPeers.filter { !$0.id.hasPrefix("web-") }
        peers = filteredPeers
        for peer in filteredPeers {
            peerMap[peer.id] = peer
        }
        revokedPeerIds = Set(settings.value.lanSyncRevokedPeerIds)
        if filteredPeers.count != settings.value.lanSyncPeers.count {
            var p = settings.value
            p.lanSyncPeers = filteredPeers
            settings.value = p
        }
        if settings.value.lanSyncEnabled {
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
        phoneToMac = enabled
        if settings.value.lanSyncPhoneToMac != enabled {
            var p = settings.value
            p.lanSyncPhoneToMac = enabled
            settings.value = p
        }
    }

    func setMacToPhone(_ enabled: Bool) {
        macToPhone = enabled
        if settings.value.lanSyncMacToPhone != enabled {
            var p = settings.value
            p.lanSyncMacToPhone = enabled
            settings.value = p
        }
    }

    func isPeerOnline(_ id: String) -> Bool {
        peersLock.lock()
        let seen = peerOnlineAt[id]
        peersLock.unlock()
        guard let seen else { return false }
        return Date().timeIntervalSince(seen) < 75
    }

    func setPeerPhoneToMac(_ id: String, enabled: Bool) {
        updatePeer(id) { $0.phoneToMac = enabled }
    }

    func setPeerMacToPhone(_ id: String, enabled: Bool) {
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

    private func resolvePeer(_ req: HTTPRequest) -> LanSyncPeer? {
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

    private struct HTTPRequest {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
        let remoteIP: String
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        let remoteIP = Self.endpointHost(connection.endpoint)
        var buffer = Data()
        var headerEnd: Int?
        var expectedBodyLength = 0

        func receiveNext() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else {
                    connection.cancel()
                    return
                }
                if let data, !data.isEmpty {
                    buffer.append(data)
                }
                if buffer.count > self.maxBodyBytes + 65536 {
                    self.sendResponse(connection, status: 413, contentType: "application/json; charset=utf-8",
                                      body: Data("{\"ok\":false,\"error\":\"内容超过 50MB 限制\"}".utf8))
                    return
                }
                if headerEnd == nil, let sep = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    headerEnd = sep.upperBound
                    let headerText = String(decoding: buffer[..<sep.lowerBound], as: UTF8.self)
                    let lines = headerText.components(separatedBy: "\r\n")
                    for line in lines.dropFirst() {
                        if let colon = line.firstIndex(of: ":") {
                            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                            if key == "content-length" {
                                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                                expectedBodyLength = Int(val) ?? 0
                                if expectedBodyLength > self.maxBodyBytes {
                                    self.sendResponse(connection, status: 413, contentType: "application/json; charset=utf-8",
                                                      body: Data("{\"ok\":false,\"error\":\"内容超过 50MB 限制\"}".utf8))
                                    return
                                }
                            }
                        }
                    }
                }
                if let end = headerEnd {
                    let haveBody = buffer.count - end
                    if haveBody >= expectedBodyLength {
                        if let req = Self.parseRequest(buffer: buffer, headerEnd: end, bodyLength: expectedBodyLength, remoteIP: remoteIP) {
                            self.route(req, on: connection)
                        } else {
                            self.sendResponse(connection, status: 400, contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8))
                        }
                        return
                    }
                }
                if isComplete || error != nil {
                    connection.cancel()
                    return
                }
                receiveNext()
            }
        }
        receiveNext()
    }

    private static func parseRequest(buffer: Data, headerEnd: Int, bodyLength: Int, remoteIP: String) -> HTTPRequest? {
        let headerData = buffer[..<(headerEnd - 4)]
        let headerText = String(decoding: headerData, as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let comps = URLComponents(string: "http://localhost" + rawTarget)
        let path = comps?.path ?? rawTarget
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        let bodyEnd = min(buffer.count, headerEnd + max(0, bodyLength))
        let body = bodyLength > 0 ? Data(buffer[headerEnd..<bodyEnd]) : Data()
        return HTTPRequest(method: method, path: path, query: query, headers: headers, body: body, remoteIP: remoteIP)
    }

    private func isAuthorized(_ req: HTTPRequest) -> Bool {
        let expected = settings.value.lanSyncToken
        guard !expected.isEmpty else { return false }
        let provided = req.headers["x-sync-token"] ?? req.query["token"] ?? ""
        let a = Array(expected.utf8)
        let b = Array(provided.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    private func route(_ req: HTTPRequest, on connection: NWConnection) {
        if req.method == "OPTIONS" {
            sendResponse(connection, status: 204, contentType: "text/plain", body: Data())
            return
        }
        if req.method == "GET" && (req.path == "/" || req.path == "/index.html") {
            let html = Self.mobileHTML(hostName: Host.current().localizedName ?? "Mac")
            sendResponse(connection, status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8))
            return
        }
        if req.method == "GET" && req.path == "/manifest.json" {
            let tokenQuery = req.query["token"].map { "?token=\($0)" } ?? ""
            let manifest = """
            {"name":"超级剪贴板","short_name":"剪贴板","start_url":"/\(tokenQuery)","display":"standalone","background_color":"#f5f6f8","theme_color":"#1677ff","icons":[{"src":"/icon.png","sizes":"192x192","type":"image/png"}]}
            """
            sendResponse(connection, status: 200, contentType: "application/manifest+json; charset=utf-8", body: Data(manifest.utf8))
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
        let allowPhoneToMac = peer.phoneToMac
        let allowMacToPhone = peer.macToPhone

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
                sendJSON(connection, status: 403, object: ["ok": false, "error": "电脑端已暂停向「\(peer.name)」同步"])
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
                sendJSON(connection, status: 403, object: ["ok": false, "error": "电脑端已暂停接收「\(peer.name)」同步"])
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

    private func handleListItems(_ req: HTTPRequest, on connection: NWConnection) {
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
            let filename = p.kind == .image ? "clipboard-\(id).png" : url.lastPathComponent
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

    private func senderLabel(_ req: HTTPRequest) -> String {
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

    private func handleSmartPush(_ req: HTTPRequest, on connection: NWConnection) {
        let ct = (req.headers["content-type"] ?? "").lowercased()
        if ct.contains("multipart/form-data"),
            let part = Self.extractMultipartPart(body: req.body, contentType: req.headers["content-type"] ?? "")
        {
            var mergedHeaders = req.headers
            if let partCT = part.contentType, !partCT.isEmpty {
                mergedHeaders["content-type"] = partCT
            }
            if let fn = part.fileName, !fn.isEmpty {
                mergedHeaders["x-file-name"] = fn.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fn
            }
            let synthetic = HTTPRequest(
                method: req.method, path: req.path, query: req.query,
                headers: mergedHeaders, body: part.data, remoteIP: req.remoteIP
            )
            handleSmartPush(synthetic, on: connection)
            return
        }
        if ct.hasPrefix("image/") || Self.looksLikeImageData(req.body) {
            handlePushImage(req, on: connection)
            return
        }
        if ct.contains("application/json"),
            let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]
        {
            if let imgB64 = (obj["image"] as? String) ?? (obj["imageBase64"] as? String),
                let decoded = Self.decodeBase64Image(imgB64)
            {
                var headers = req.headers
                if let fn = obj["filename"] as? String, !fn.isEmpty {
                    headers["x-file-name"] = fn.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fn
                }
                let synthetic = HTTPRequest(
                    method: req.method, path: req.path, query: req.query,
                    headers: headers, body: decoded, remoteIP: req.remoteIP
                )
                handlePushImage(synthetic, on: connection)
                return
            }
            if let text = (obj["text"] as? String) ?? (obj["content"] as? String) {
                let synthetic = HTTPRequest(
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

    private struct MultipartPart {
        let data: Data
        let fileName: String?
        let contentType: String?
    }

    private static func extractMultipartPart(body: Data, contentType: String) -> MultipartPart? {
        guard let bRange = contentType.range(of: "boundary=", options: .caseInsensitive) else { return nil }
        var boundary = String(contentType[bRange.upperBound...])
        if let semi = boundary.firstIndex(of: ";") { boundary = String(boundary[..<semi]) }
        boundary = boundary.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        guard !boundary.isEmpty else { return nil }
        let delim = Data("--\(boundary)".utf8)
        let headerSep = Data("\r\n\r\n".utf8)
        var cursor = body.startIndex
        var textFallback: MultipartPart?
        while let start = body.range(of: delim, in: cursor..<body.endIndex) {
            var partStart = start.upperBound
            if partStart + 2 <= body.endIndex && body[partStart] == 0x2D && body[partStart + 1] == 0x2D {
                break
            }
            if partStart + 2 <= body.endIndex && body[partStart] == 0x0D && body[partStart + 1] == 0x0A {
                partStart += 2
            }
            let nextRange = body.range(of: delim, in: partStart..<body.endIndex)
            let partEndRaw = nextRange?.lowerBound ?? body.endIndex
            cursor = nextRange?.lowerBound ?? body.endIndex
            guard let sep = body.range(of: headerSep, in: partStart..<partEndRaw) else { continue }
            var dataEnd = partEndRaw
            if dataEnd >= sep.upperBound + 2 && body[dataEnd - 2] == 0x0D && body[dataEnd - 1] == 0x0A {
                dataEnd -= 2
            }
            let partData = Data(body[sep.upperBound..<dataEnd])
            guard !partData.isEmpty else { continue }
            let headerText = String(decoding: body[partStart..<sep.lowerBound], as: UTF8.self)
            var fileName: String?
            var partCT: String?
            for line in headerText.components(separatedBy: "\r\n") {
                let lower = line.lowercased()
                if lower.hasPrefix("content-type:") {
                    partCT = line.dropFirst("content-type:".count).trimmingCharacters(in: .whitespaces)
                } else if lower.hasPrefix("content-disposition:"), let fnRange = line.range(of: "filename=\"") {
                    let tail = line[fnRange.upperBound...]
                    if let endQuote = tail.firstIndex(of: "\"") {
                        fileName = String(tail[..<endQuote])
                    }
                }
            }
            let candidate = MultipartPart(data: partData, fileName: fileName, contentType: partCT)
            if fileName != nil || (partCT?.lowercased().hasPrefix("image/") ?? false) || looksLikeImageData(partData) {
                return candidate
            }
            if textFallback == nil { textFallback = candidate }
        }
        return textFallback
    }

    private static func decodeBase64Image(_ raw: String) -> Data? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comma = s.firstIndex(of: ","), s.hasPrefix("data:") {
            s = String(s[s.index(after: comma)...])
        }
        let cleaned = s.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        return Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters)
    }

    private static func looksLikeImageData(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let b = [UInt8](data.prefix(12))
        // PNG
        if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return true }
        // JPEG
        if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return true }
        // GIF
        if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38 { return true }
        // WEBP (RIFF....WEBP)
        if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46
            && b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return true }
        // HEIC/HEIF (....ftyp)
        if b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 { return true }
        return false
    }

    private func itemSourceLabel(_ req: HTTPRequest) -> String {
        let device = senderLabel(req)
        if let raw = req.headers["x-sync-source"]?.removingPercentEncoding {
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tag.isEmpty {
                return "\(device) · \(String(tag.prefix(12)))"
            }
        }
        return device
    }

    private func handlePushText(_ req: HTTPRequest, on connection: NWConnection) {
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

    private func handlePushImage(_ req: HTTPRequest, on connection: NWConnection) {
        guard !req.body.isEmpty, let img = NSImage(data: req.body),
            let tiff = img.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:])
        else {
            sendJSON(connection, status: 400, object: ["ok": false, "error": "图片数据无效"])
            return
        }
        if isDuplicatePush(req.body) {
            sendJSON(connection, status: 200, object: ["ok": true, "kind": "image", "duplicate": true])
            return
        }
        let rawName = req.headers["x-file-name"]?.removingPercentEncoding ?? "手机图片"
        let sender = itemSourceLabel(req)
        DispatchQueue.main.async {
            let item = NSPasteboardItem()
            item.setData(png, forType: .png)
            item.setString(sender, forType: ClipboardMonitor.remoteSourceType)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([item])
            HUD.shared.show("📱 已从「\(sender)」同步图片")
            self.recordEvent("同步图片「\(rawName)」· \(sender)")
        }
        sendJSON(connection, status: 200, object: ["ok": true, "kind": "image"])
    }

    private func handlePushFile(_ req: HTTPRequest, on connection: NWConnection) {
        guard !req.body.isEmpty else {
            sendJSON(connection, status: 400, object: ["ok": false, "error": "文件为空"])
            return
        }
        if isDuplicatePush(req.body) {
            sendJSON(connection, status: 200, object: ["ok": true, "kind": "file", "duplicate": true])
            return
        }
        let rawName = req.headers["x-file-name"]?.removingPercentEncoding ?? "phone-file.bin"
        let safeName = Self.sanitizeFileName(rawName)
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

    private static func sanitizeFileName(_ name: String) -> String {
        let base = URL(fileURLWithPath: name).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? "file-\(Int(Date().timeIntervalSince1970))" : base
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

    // MARK: - Minimal Cross-Device Clipboard Mobile Page (Android & iOS Universal)

    private static func mobileHTML(hostName: String) -> String {
        let escapedHost = hostName
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,viewport-fit=cover">
        <meta name="theme-color" content="#1677ff">
        <link rel="icon" href="/icon.png">
        <link rel="apple-touch-icon" href="/icon.png">
        <title>超级剪贴板</title>
        <style>
        :root{--bg:#f4f6f9;--card:#fff;--text:#14171f;--sub:#647084;--line:#e6e9ef;--brand:#1677ff;--brand-bg:#edf4ff;--ok:#16a34a;--err:#dc2626}
        @media(prefers-color-scheme:dark){:root{--bg:#0f1218;--card:#181c24;--text:#f1f5f9;--sub:#94a3b8;--line:#272d3a;--brand:#4c9aff;--brand-bg:#1b283f}}
        *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
        body{margin:0;min-height:100vh;background:var(--bg);color:var(--text);font-family:-apple-system,BlinkMacSystemFont,"PingFang SC","Noto Sans SC",sans-serif;display:flex;align-items:center;justify-content:center;padding:20px}
        .card{width:100%;max-width:380px;background:var(--card);border:1px solid var(--line);border-radius:20px;padding:24px 20px;text-align:center}
        .icon{width:56px;height:56px;border-radius:14px;display:block;margin:0 auto 12px}
        h1{margin:0;font-size:19px;font-weight:700}
        .status{margin:8px 0 20px;font-size:13px;color:var(--sub);display:inline-flex;align-items:center;gap:6px}
        .dot{width:8px;height:8px;border-radius:50%;background:#9ca3af}
        .dot.ok{background:var(--ok);box-shadow:0 0 0 3px rgba(22,163,74,.18)}
        .dot.err{background:var(--err)}
        .stack{display:flex;flex-direction:column;gap:10px}
        .btn{width:100%;border:0;border-radius:12px;padding:13px 16px;font-size:15px;font-weight:600;cursor:pointer;display:flex;align-items:center;justify-content:center;text-decoration:none}
        .btn:active{opacity:.8}
        .btn-primary{background:var(--brand);color:#fff}
        .btn-soft{background:var(--brand-bg);color:var(--brand)}
        .steps{margin-top:14px;text-align:left;font-size:12.5px;color:var(--sub);line-height:1.6;background:var(--bg);border-radius:12px;padding:12px}
        .toast{position:fixed;left:50%;bottom:28px;transform:translateX(-50%);background:#111827;color:#fff;padding:10px 16px;border-radius:999px;font-size:13px;opacity:0;pointer-events:none;transition:opacity .2s}
        .toast.show{opacity:1}
        .hidden{display:none}
        </style>
        </head>
        <body>
        <div class="card">
          <img class="icon" src="/icon.png" alt="">
          <h1>超级剪贴板</h1>
          <div class="status"><span class="dot" id="dot"></span><span id="status-text">连接 \(escapedHost)…</span></div>

          <div class="hidden" id="auth-box" style="font-size:13px;color:var(--err)">配对密钥无效，请在电脑端重新扫码</div>

          <div class="stack hidden" id="android-box">
            <button class="btn btn-primary" onclick="pairAndroidApp()">一键绑定这台电脑</button>
            <a class="btn btn-soft hidden" id="apk-dl-btn" href="/android-helper.apk" download>下载安卓助手 APK</a>
          </div>

          <div class="stack hidden" id="ios-box">
            <button class="btn btn-primary" onclick="copyPushEndpoint()">复制推送地址（iPhone 快捷指令）</button>
            <div class="steps">
              1. 打开「快捷指令」新建指令，勾选「在共享表单中显示」。<br>
              2. 添加「获取 URL 内容」，地址粘贴上方链接，方法选 POST，请求体选「文件」并设为「快捷指令输入」。<br>
              3. 截屏点分享选该指令，或绑到「轻点背面」即可秒传电脑。
            </div>
          </div>
        </div>

        <div class="toast" id="toast"></div>

        <script>
        const urlParams = new URLSearchParams(location.search);
        const token = urlParams.get('token') || '';
        const ua = navigator.userAgent || '';
        const isIOS = /iPhone|iPad|iPod/i.test(ua);
        let cfg = { deviceId: '', host: '\(escapedHost)', ip: location.hostname, port: location.port || '21980', hasAndroidApk: false };

        function toast(msg) {
          const el = document.getElementById('toast');
          el.textContent = msg;
          el.classList.add('show');
          clearTimeout(el._t);
          el._t = setTimeout(() => el.classList.remove('show'), 2000);
        }

        function setOnline(ok, text) {
          document.getElementById('dot').className = 'dot ' + (ok ? 'ok' : 'err');
          document.getElementById('status-text').textContent = text;
        }

        function pairAndroidApp() {
          if (!token) { toast('请重新扫码'); return; }
          const url = 'superclip://pair?id=' + encodeURIComponent(cfg.deviceId || (cfg.ip + ':' + cfg.port))
            + '&name=' + encodeURIComponent(cfg.host || 'Mac')
            + '&host=' + encodeURIComponent(cfg.ip || location.hostname)
            + '&port=' + encodeURIComponent(cfg.port || '21980')
            + '&token=' + encodeURIComponent(token);
          location.href = url;
        }

        function copyPushEndpoint() {
          const text = 'http://' + (cfg.ip || location.hostname) + ':' + (cfg.port || '21980') + '/api/push?token=' + encodeURIComponent(token);
          if (navigator.clipboard && window.isSecureContext) {
            navigator.clipboard.writeText(text).then(() => toast('✅ 已复制推送地址')).catch(() => fallbackCopy(text));
          } else {
            fallbackCopy(text);
          }
        }

        function fallbackCopy(text) {
          const ta = document.createElement('textarea');
          ta.value = text; ta.style.position = 'fixed'; ta.style.opacity = '0';
          document.body.appendChild(ta); ta.focus(); ta.select();
          let ok = false; try { ok = document.execCommand('copy'); } catch {}
          document.body.removeChild(ta);
          toast(ok ? '✅ 已复制推送地址' : '复制失败，请重试');
        }

        async function init() {
          if (!token) {
            document.getElementById('auth-box').classList.remove('hidden');
            setOnline(false, '未配对');
            return;
          }
          try {
            const r = await fetch('/api/config', { headers: { 'X-Sync-Token': token, 'X-Peer-Silent': '1' } });
            if (r.status === 401) {
              document.getElementById('auth-box').classList.remove('hidden');
              setOnline(false, '密钥失效');
              return;
            }
            const j = await r.json();
            if (!r.ok || !j.ok) throw new Error();
            cfg.deviceId = j.deviceId || '';
            cfg.host = j.host || cfg.host;
            cfg.ip = j.ip || location.hostname;
            cfg.port = String(j.port || location.port || '21980');
            cfg.hasAndroidApk = !!j.hasAndroidApk;
            setOnline(true, '已连接 · ' + cfg.host);
            if (isIOS) {
              document.getElementById('ios-box').classList.remove('hidden');
            } else {
              document.getElementById('android-box').classList.remove('hidden');
              document.getElementById('apk-dl-btn').classList.toggle('hidden', !cfg.hasAndroidApk);
            }
          } catch {
            setOnline(false, '连接断开');
          }
        }
        init();
        </script>
        </body>
        </html>
        """
    }
}
