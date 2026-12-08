import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Minimal stubs so core production modules (Models, DatabaseManager, QRCodeHelper,
// LanSyncHTTP, LanSyncServer) compile and run end-to-end without launching NSApplication UI.
final class HUD {
    static let shared = HUD()
    var messages: [String] = []
    func show(_ message: String, duration: TimeInterval = 1.1) {
        messages.append(message)
    }
}

enum ClipboardMonitor {
    static let ownType = NSPasteboard.PasteboardType("com.qingda.superclipboard.restored")
    static let remoteSourceType = NSPasteboard.PasteboardType("com.qingda.superclipboard.remoteSource")
}

enum PasteEngine {
    static var lastWrittenItems: [NSPasteboardItem] = []
    @discardableResult static func write(_ items: [NSPasteboardItem], to board: NSPasteboard = .general) -> Bool {
        lastWrittenItems = items
        return !items.isEmpty
    }
}

enum FilePreviewKind {
    static func isImageFile(path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(ext)
    }
}

final class AppDelegate {
    static let shared = AppDelegate()
    var changedCount = 0
    var enqueuedRecognition: [(String, Bool)] = []
    func updateStatusIndicator() {}
    func changed() { changedCount += 1 }
    func enqueueImageRecognition(hash: String, withOCR: Bool) {
        enqueuedRecognition.append((hash, withOCR))
    }
}

// MARK: - Lightweight Assertion Harness

private var passedTests = 0
private var failedTests = 0

private func check(_ condition: @autoclosure () throws -> Bool, _ message: String, file: String = #file, line: Int = #line) rethrows {
    if try !condition() {
        failedTests += 1
        fputs("  FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)] \(message)\n", stderr)
    }
}

private func runTest(_ name: String, _ body: () throws -> Void) {
    let before = failedTests
    do {
        try body()
    } catch {
        failedTests += 1
        fputs("  ERROR [\(name)] \(error)\n", stderr)
    }
    if failedTests == before {
        passedTests += 1
        print("  PASS \(name)")
    } else {
        fputs("  FAILED \(name)\n", stderr)
    }
}

private func makeTempDir(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeTestImageData(width: Int, height: Int, alpha: UInt8, format: UTType) throws -> Data {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    for y in 0..<height {
        for x in 0..<width {
            let idx = (y * width + x) * 4
            // Smooth photo-like blocks + subtle grain: realistic PNG > 200KB while JPEG compresses > 50%
            let bx = (x / 8) * 17
            let by = (y / 8) * 29
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let jitter = Int((seed >> 56) & 0x0F)
            let r = (bx + by + jitter) & 0xFF
            let g = (bx * 2 + by + jitter) & 0xFF
            let b = (bx + by * 3 + jitter) & 0xFF
            pixels[idx] = UInt8((r * Int(alpha)) / 255)
            pixels[idx + 1] = UInt8((g * Int(alpha)) / 255)
            pixels[idx + 2] = UInt8((b * Int(alpha)) / 255)
            pixels[idx + 3] = alpha
        }
    }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let cg = ctx.makeImage() else {
        throw ClipError("无法生成测试图像")
    }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, format.identifier as CFString, 1, nil) else {
        throw ClipError("无法创建图像编码器")
    }
    CGImageDestinationAddImage(dest, cg, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw ClipError("无法完成图像编码")
    }
    return out as Data
}

private func syncHTTPRequest(
    port: UInt16,
    method: String,
    path: String,
    headers: [String: String] = [:],
    body: Data = Data()
) throws -> (status: Int, data: Data) {
    let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
    var req = URLRequest(url: url, timeoutInterval: 5)
    req.httpMethod = method
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    if !body.isEmpty { req.httpBody = body }

    let sem = DispatchSemaphore(value: 0)
    var resultStatus = 0
    var resultData = Data()
    var resultError: Error?

    let cfg = URLSessionConfiguration.ephemeral
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    let session = URLSession(configuration: cfg)
    session.dataTask(with: req) { data, response, error in
        resultError = error
        resultData = data ?? Data()
        resultStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + 6)
    session.invalidateAndCancel()
    if let resultError { throw resultError }
    return (resultStatus, resultData)
}

// MARK: - Test Cases

@main
struct SuperClipboardTestRunner {
    static func main() {
        print("Running SuperClipboard unit & integration tests...")

        runTest("QueryFilter parses syntax tokens and quoted phrases") {
            let q = QueryFilter("type:image app:Chrome is:fav is:pin from:phone \"hello world\" 剪贴板")
            check(q.kinds == ["image"], "expected type:image")
            check(q.apps == ["Chrome"], "expected app:Chrome")
            check(q.favorites, "expected is:fav")
            check(q.pins, "expected is:pin")
            check(q.source == .phone, "expected from:phone")
            check(q.terms == ["hello world", "剪贴板"], "unexpected terms: \(q.terms)")

            let qLocal = QueryFilter("from:local")
            check(qLocal.source == .local, "expected from:local")
        }

        runTest("DatabaseManager FTS5 trigram + short-term search & source filter") {
            let dir = try makeTempDir("sc-db-search")
            defer { try? FileManager.default.removeItem(at: dir) }
            let db = try DatabaseManager(root: dir)

            let local = ClipPayload.text("SwiftUI 剪贴板管理器", app: "Xcode", bundle: "com.apple.dt.Xcode")
            let phone = ClipPayload.text("手机同步测试 AB", app: "Redmi · 剪贴板", bundle: DatabaseManager.remoteBundleID)
            try db.capture(local)
            try db.capture(phone)

            // >= 3 unicode scalars uses FTS5 trigram
            let ftsHits = try db.fetch(query: "剪贴板")
            check(ftsHits.count == 1 && ftsHits[0].app == "Xcode", "trigram search failed")

            // < 3 unicode scalars falls back to instr
            let shortHits = try db.fetch(query: "AB")
            check(shortHits.count == 1 && shortHits[0].app == "Redmi · 剪贴板", "short query fallback failed")

            let phoneOnly = try db.fetch(source: .phone)
            check(phoneOnly.count == 1 && phoneOnly[0].app == "Redmi · 剪贴板", "phone source filter failed")

            let localOnly = try db.fetch(source: .local)
            check(localOnly.count == 1 && localOnly[0].app == "Xcode", "local source filter failed")
        }

        runTest("DatabaseManager edit merges duplicate hash without UNIQUE error") {
            let dir = try makeTempDir("sc-db-edit-merge")
            defer { try? FileManager.default.removeItem(at: dir) }
            let db = try DatabaseManager(root: dir)

            try db.saveGroup("常用", id: nil)
            let groupId = try db.groups().first!.id

            let first = ClipPayload.text("重复目标文本", app: "Notes", bundle: "com.apple.Notes")
            let second = ClipPayload.text("待编辑文本", app: "Safari", bundle: "com.apple.Safari")
            try db.capture(first)
            try db.capture(second)

            let allBefore = try db.fetch()
            check(allBefore.count == 2, "expected 2 items before edit")
            let secondItem = allBefore.first(where: { $0.preview == "待编辑文本" })!
            let firstItem = allBefore.first(where: { $0.preview == "重复目标文本" })!

            try db.toggle(secondItem.id, pin: false) // favorite second
            try db.toggle(secondItem.id, pin: true)  // pin second
            try db.incrementPasteCount(secondItem.id)
            try db.updateNote(secondItem.id, note: "重要备注")
            try db.assign(secondItem.id, group: groupId, include: true)

            let mergedId = try db.edit(secondItem.id, text: "重复目标文本")
            check(mergedId == firstItem.id, "expected merged id to equal first item id")
            try check(db.count() == 1, "expected count == 1 after merge")

            let merged = try db.payload(mergedId)
            check(merged.favorite, "expected favorite preserved on merge")
            check(merged.pinned, "expected pinned preserved on merge")
            check((merged.pasteCount ?? 0) == 1, "expected pasteCount preserved on merge")
            check(merged.note == "重要备注", "expected note preserved on merge")
            check(merged.groups.contains(groupId), "expected group membership preserved on merge")

            // Editing by hash should also succeed without nested transaction issues
            let sameId = try db.edit(hash: merged.hash, text: "修改后的独立文本")
            check(sameId == mergedId, "expected edit by hash to keep id")
            try check(db.payload(sameId).body == "修改后的独立文本", "expected updated body")
        }

        runTest("DatabaseManager image compression respects alpha & JPEG passthrough") {
            // Large opaque PNG -> compresses to JPEG
            let opaquePNG = try makeTestImageData(width: 600, height: 600, alpha: 255, format: .png)
            check(opaquePNG.count >= 200 * 1024, "test opaque PNG should be >= 200KB (got \(opaquePNG.count))")
            let compressed = DatabaseManager.prepareImageForStorage(rawData: opaquePNG, compress: true, quality: 0.85)
            check(compressed.ext == "jpg", "expected opaque large PNG to compress to jpg, got \(compressed.ext)")
            check(compressed.data.count < opaquePNG.count, "expected compressed jpeg to be smaller")

            // Large semi-transparent PNG -> stays PNG
            let transparentPNG = try makeTestImageData(width: 600, height: 600, alpha: 120, format: .png)
            let keptPNG = DatabaseManager.prepareImageForStorage(rawData: transparentPNG, compress: true, quality: 0.85)
            check(keptPNG.ext == "png", "expected transparent PNG to stay png")

            // Raw JPEG -> passthrough zero re-encode
            let rawJPG = try makeTestImageData(width: 300, height: 300, alpha: 255, format: .jpeg)
            let passthrough = DatabaseManager.prepareImageForStorage(rawData: rawJPG, compress: true, quality: 0.85)
            check(passthrough.ext == "jpg" && passthrough.data == rawJPG, "expected raw JPEG zero re-encode passthrough")
        }

        runTest("DatabaseManager backup and merge restore") {
            let dirA = try makeTempDir("sc-db-a")
            let dirB = try makeTempDir("sc-db-b")
            let backupURL = dirA.appendingPathComponent("test.scbackup")
            defer {
                try? FileManager.default.removeItem(at: dirA)
                try? FileManager.default.removeItem(at: dirB)
            }

            let dbA = try DatabaseManager(root: dirA)
            let txt = ClipPayload.text("备份恢复文本测试", app: "Terminal", bundle: "com.apple.Terminal")
            try dbA.capture(txt)
            let jpg = try makeTestImageData(width: 120, height: 80, alpha: 255, format: .jpeg)
            let imgPayload = ClipPayload(
                hash: ClipPayload.hex(SHA256.hash(data: jpg)),
                kind: .image,
                body: "",
                app: "Phone",
                bundle: DatabaseManager.remoteBundleID,
                bytes: jpg.count,
                width: 120,
                height: 80
            )
            try dbA.capture(imgPayload, png: jpg, compressImages: true)

            var prefs = Preferences()
            prefs.opacity = 0.88
            try dbA.backup(to: backupURL, settings: prefs)

            let dbB = try DatabaseManager(root: dirB)
            let restoredPrefs = try dbB.restore(from: backupURL)
            check(abs(restoredPrefs.opacity - 0.88) < 0.001, "expected restored opacity")
            try check(dbB.count() == 2, "expected 2 restored items")

            // Remote cleanup preserves nothing when includeProtected = true
            let report = try dbB.cleanRemoteItems(includeProtected: true)
            check(report.deletedCount == 1, "expected 1 remote item cleaned")
            try check(dbB.count() == 1, "expected local item preserved after remote cleanup")
        }

        runTest("LanSyncHTTPParser handles Content-Length, chunked encoding, multipart, manifest & filename") {
            // 1. Standard Content-Length
            let clRaw = Data("POST /api/push?token=abc HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello".utf8)
            switch LanSyncHTTPParser.parseFrame(buffer: clRaw, maxBodyBytes: 1024, remoteIP: "192.168.1.9") {
            case .complete(let req):
                check(req.method == "POST" && req.path == "/api/push", "bad request line")
                check(req.query["token"] == "abc", "bad query parsing")
                check(String(decoding: req.body, as: UTF8.self) == "hello", "bad body")
            default:
                check(false, "expected complete Content-Length frame")
            }

            // 2. Transfer-Encoding: chunked (partial then complete)
            let chunkPart1 = Data("POST /api/push HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=1\r\nhello\r\n".utf8)
            if case .incomplete = LanSyncHTTPParser.parseFrame(buffer: chunkPart1, maxBodyBytes: 1024, remoteIP: "127.0.0.1") {
                // ok
            } else {
                check(false, "expected incomplete chunked frame")
            }
            var chunkFull = chunkPart1
            chunkFull.append(Data("6\r\n world\r\n0\r\n\r\n".utf8))
            switch LanSyncHTTPParser.parseFrame(buffer: chunkFull, maxBodyBytes: 1024, remoteIP: "127.0.0.1") {
            case .complete(let req):
                check(String(decoding: req.body, as: UTF8.self) == "hello world", "bad chunked body decode")
            default:
                check(false, "expected complete chunked frame")
            }

            // 3. Payload too large on chunked
            if case .payloadTooLarge = LanSyncHTTPParser.parseFrame(buffer: chunkFull, maxBodyBytes: 8, remoteIP: "127.0.0.1") {
                // ok
            } else {
                check(false, "expected payloadTooLarge for chunked body > limit")
            }

            // 4. Safe manifest JSON escaping
            let evilToken = "abc\",\"injected\":\"1"
            let manifestData = LanSyncHTTPParser.buildManifestJSON(token: evilToken)
            let jsonObj = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
            check(jsonObj != nil && jsonObj?["injected"] == nil, "manifest JSON must escape special token characters")

            // 5. Filename sanitization against traversal
            check(LanSyncHTTPParser.sanitizeFileName("../../etc/passwd") == "passwd", "traversal should reduce to basename")
            check(LanSyncHTTPParser.sanitizeFileName("..").hasPrefix("file-"), "dotdot should fallback")

            // 6. Multipart extraction
            let mpBody = Data(
                "--BOUND\r\nContent-Disposition: form-data; name=\"file\"; filename=\"note.txt\"\r\nContent-Type: text/plain\r\n\r\nhi there\r\n--BOUND--\r\n".utf8
            )
            let part = LanSyncHTTPParser.extractMultipartPart(body: mpBody, contentType: "multipart/form-data; boundary=BOUND")
            check(part?.fileName == "note.txt" && String(decoding: part?.data ?? Data(), as: UTF8.self) == "hi there", "multipart parse failed")
        }

        runTest("LanSyncManager end-to-end HTTP gating (global + per-peer) & direct JPEG push") {
            let dir = try makeTempDir("sc-lansync-e2e")
            defer { try? FileManager.default.removeItem(at: dir) }
            let db = try DatabaseManager(root: dir)
            let settings = AppSettings(root: dir)
            var prefs = settings.value
            prefs.lanSyncPort = UInt16.random(in: 35000...45000)
            prefs.lanSyncEnabled = false
            settings.value = prefs

            let manager = LanSyncManager(db: db, settings: settings, autoStart: false)
            manager.start()
            defer { manager.stop() }

            // Wait for NWListener to become ready (run main RunLoop briefly)
            let deadline = Date().addingTimeInterval(3)
            while !manager.isRunning && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            check(manager.isRunning, "LanSyncManager failed to start listener: \(manager.lastError)")
            guard manager.isRunning else { return }

            let port = manager.activePort
            let token = manager.token
            let deviceHeaders = [
                "X-Sync-Token": token,
                "X-Device-Id": "android-test-01",
                "X-Device-Name": "TestPhone",
            ]

            // Unauthorized without token -> 401
            let unauth = try syncHTTPRequest(port: port, method: "GET", path: "/api/config")
            check(unauth.status == 401, "expected 401 without token, got \(unauth.status)")

            // Authorized config registers peer; default phoneToMac=true, macToPhone=false
            let cfg1 = try syncHTTPRequest(port: port, method: "GET", path: "/api/config", headers: deviceHeaders)
            check(cfg1.status == 200, "expected 200 for /api/config, got \(cfg1.status)")
            let obj1 = try JSONSerialization.jsonObject(with: cfg1.data) as? [String: Any]
            check(obj1?["phoneToMac"] as? Bool == true, "expected default phoneToMac=true")
            check(obj1?["macToPhone"] as? Bool == false, "expected default macToPhone=false")

            // Global pause phoneToMac -> push MUST return 403
            manager.setPhoneToMac(false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let blockedPush = try syncHTTPRequest(
                port: port, method: "POST", path: "/api/push",
                headers: deviceHeaders.merging(["Content-Type": "text/plain; charset=utf-8"]) { _, new in new },
                body: Data("blocked text".utf8)
            )
            check(blockedPush.status == 403, "expected 403 when global phoneToMac is false, got \(blockedPush.status)")

            // Enabling peer phoneToMac re-enables global gate automatically
            manager.setPeerPhoneToMac("android-test-01", enabled: true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            check(manager.phoneToMac == true, "expected global phoneToMac auto-enabled")

            // Push JPEG image directly -> stored in DB immediately without ClipboardMonitor polling
            let jpg = try makeTestImageData(width: 160, height: 90, alpha: 255, format: .jpeg)
            let imgPush = try syncHTTPRequest(
                port: port, method: "POST", path: "/api/push",
                headers: deviceHeaders.merging([
                    "Content-Type": "image/jpeg",
                    "X-File-Name": "shot.jpg",
                    "X-Sync-Source": "截屏".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "shot",
                ]) { _, new in new },
                body: jpg
            )
            check(imgPush.status == 200, "expected 200 for image push, got \(imgPush.status)")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let items = try db.fetch(source: .phone)
            check(items.count == 1 && items[0].kind == .image, "expected direct DB capture of pushed phone image")
            check(items[0].width == 160 && items[0].height == 90, "expected image dimensions preserved")
            check(AppDelegate.shared.enqueuedRecognition.count == 1, "expected OCR queued for pushed image")

            // Mac -> Phone gating: enabling peer macToPhone also enables global; global off blocks /api/latest
            manager.setPeerMacToPhone("android-test-01", enabled: true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let latestOK = try syncHTTPRequest(port: port, method: "GET", path: "/api/latest", headers: deviceHeaders)
            check(latestOK.status == 200, "expected 200 for /api/latest when enabled, got \(latestOK.status)")

            manager.setMacToPhone(false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let latestBlocked = try syncHTTPRequest(port: port, method: "GET", path: "/api/latest", headers: deviceHeaders)
            check(latestBlocked.status == 403, "expected 403 for /api/latest when global macToPhone is false, got \(latestBlocked.status)")
        }

        print("Tests finished: \(passedTests) passed, \(failedTests) failed.")
        if failedTests > 0 {
            exit(1)
        }
    }
}
