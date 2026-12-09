import AppKit
import CryptoKit
import ImageIO
import NaturalLanguage
import SQLite3
import UniformTypeIdentifiers

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private enum Value {
    case str(String)
    case num(Int64)
    case real(Double)
    case blob(Data?)
    case null
    static func flag(_ b: Bool) -> Self { .num(b ? 1 : 0) }
}
private struct Row {
    let s: OpaquePointer
    func str(_ i: Int32) -> String {
        guard let p = sqlite3_column_text(s, i) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(s, i))), as: UTF8.self)
    }
    func num(_ i: Int32) -> Int64 { sqlite3_column_int64(s, i) }
    func blob(_ i: Int32) -> Data? {
        sqlite3_column_blob(s, i).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(s, i))) }
    }
}

private func visitRows(_ handle: OpaquePointer?, _ sql: String, _ values: [Value] = [],
                       _ visit: (Row) throws -> Void) throws {
    var ptr: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &ptr, nil) == SQLITE_OK, let s = ptr else { throw ClipError(String(cString: sqlite3_errmsg(handle))) }
    defer { sqlite3_finalize(s) }
    for (n, v) in values.enumerated() {
        let i = Int32(n + 1)
        let status: Int32
        switch v {
        case .str(let x): status = sqlite3_bind_text(s, i, x, Int32(clamping: x.utf8.count), transient)
        case .num(let x): status = sqlite3_bind_int64(s, i, x)
        case .real(let x): status = sqlite3_bind_double(s, i, x)
        case .blob(let data):
            if let data {
                status = data.withUnsafeBytes {
                    sqlite3_bind_blob(s, i, $0.baseAddress, Int32(clamping: $0.count), transient)
                }
            } else {
                status = sqlite3_bind_null(s, i)
            }
        case .null: status = sqlite3_bind_null(s, i)
        }
        guard status == SQLITE_OK else { throw ClipError(String(cString: sqlite3_errmsg(handle))) }
    }
    while true {
        switch sqlite3_step(s) {
        case SQLITE_ROW: try visit(Row(s: s))
        case SQLITE_DONE: return
        default: throw ClipError(String(cString: sqlite3_errmsg(handle)))
        }
    }
}

final class DatabaseManager {
    static let remoteBundleID = "remote.cross-device"
    static let standardRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SuperClipboard", isDirectory: true)
    let root: URL
    private let fm = FileManager.default
    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let thumbs = NSCache<NSString, NSImage>()
    private let columns = "hash,kind,body,paths,rtf,html,time,app,bundle,bytes,width,height,ocr,qr,fav,pin"

    init(root: URL = standardRoot) throws {
        self.root = root
        for dir in ["", "images", "thumbs", "rich_images", "rich_videos"] {
            try fm.createDirectory(
                at: root.appendingPathComponent(dir), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        guard sqlite3_open(root.appendingPathComponent("history.sqlite").path, &handle) == SQLITE_OK else {
            throw ClipError("无法打开历史数据库")
        }
        sqlite3_busy_timeout(handle, 5000)
        let schema = """
            PRAGMA journal_mode=WAL;
            PRAGMA foreign_keys=ON;
            PRAGMA cache_size=-2048;
            CREATE TABLE IF NOT EXISTS items(id INTEGER PRIMARY KEY, hash TEXT UNIQUE NOT NULL, kind TEXT NOT NULL,
              body TEXT NOT NULL, paths TEXT NOT NULL, rtf BLOB, html BLOB, time REAL NOT NULL, app TEXT NOT NULL,
              bundle TEXT NOT NULL, bytes INTEGER NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL,
              ocr TEXT NOT NULL, qr TEXT NOT NULL, fav INTEGER NOT NULL, pin INTEGER NOT NULL, preview TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS timeline ON items(pin DESC,time DESC,id DESC);
            CREATE TABLE IF NOT EXISTS recognition_queue(
              hash TEXT PRIMARY KEY REFERENCES items(hash) ON DELETE CASCADE, ocr INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS boards(id TEXT PRIMARY KEY,name TEXT UNIQUE COLLATE NOCASE NOT NULL);
            CREATE TABLE IF NOT EXISTS membership(item INTEGER REFERENCES items ON DELETE CASCADE,
              board TEXT REFERENCES boards ON DELETE CASCADE,PRIMARY KEY(item,board));
            """
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else { throw failure() }
        try transaction {
            let names = try query("PRAGMA table_info(items)") { $0.str(1) }
            if !names.contains("paste_count") {
                try run("ALTER TABLE items ADD COLUMN paste_count INTEGER NOT NULL DEFAULT 0")
            }
            if !names.contains("note") {
                try run("ALTER TABLE items ADD COLUMN note TEXT NOT NULL DEFAULT ''")
            }
            let indexed = try query("PRAGMA table_info(search)") { $0.str(1) }
            if !indexed.contains("note") { try rebuildSearchIndex() }
        }
        thumbs.countLimit = 100
        thumbs.totalCostLimit = 24 * 1024 * 1024
    }
    deinit { sqlite3_close(handle) }
    private func rebuildSearchIndex() throws {
        let sql = """
            DROP TRIGGER IF EXISTS ai;
            DROP TRIGGER IF EXISTS ad;
            DROP TRIGGER IF EXISTS au;
            DROP TABLE IF EXISTS search;
            CREATE VIRTUAL TABLE search USING fts5(body,ocr,paths,qr,note,content='items',content_rowid='id',tokenize='trigram');
            CREATE TRIGGER ai AFTER INSERT ON items BEGIN
              INSERT INTO search(rowid,body,ocr,paths,qr,note) VALUES(new.id,new.body,new.ocr,new.paths,new.qr,new.note);
            END;
            CREATE TRIGGER ad AFTER DELETE ON items BEGIN
              INSERT INTO search(search,rowid,body,ocr,paths,qr,note) VALUES('delete',old.id,old.body,old.ocr,old.paths,old.qr,old.note);
            END;
            CREATE TRIGGER au AFTER UPDATE OF body,ocr,paths,qr,note ON items BEGIN
              INSERT INTO search(search,rowid,body,ocr,paths,qr,note) VALUES('delete',old.id,old.body,old.ocr,old.paths,old.qr,old.note);
              INSERT INTO search(rowid,body,ocr,paths,qr,note) VALUES(new.id,new.body,new.ocr,new.paths,new.qr,new.note);
            END;
            INSERT INTO search(search) VALUES('rebuild');
            """
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }
    private func failure() -> ClipError { ClipError(String(cString: sqlite3_errmsg(handle))) }
    private func query<T>(_ sql: String, _ values: [Value] = [], _ map: (Row) throws -> T) throws -> [T] {
        lock.lock()
        defer { lock.unlock() }
        var result: [T] = []
        try visitRows(handle, sql, values) { result.append(try map($0)) }
        return result
    }
    private func run(_ sql: String, _ args: [Value] = []) throws { _ = try query(sql, args) { _ in 0 } }
    private func transaction<T>(_ action: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try run("BEGIN IMMEDIATE")
        do {
            let value = try action()
            try run("COMMIT")
            return value
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }
    func imageURL(_ hash: String) -> URL {
        for ext in ["jpg", "heic", "png"] {
            let url = root.appendingPathComponent("images/\(hash).\(ext)")
            if fm.fileExists(atPath: url.path) { return url }
        }
        return root.appendingPathComponent("images/\(hash).png")
    }
    private func imageURL(_ hash: String, ext: String) -> URL {
        root.appendingPathComponent("images/\(hash).\(ext)")
    }
    private func thumbURL(_ hash: String) -> URL { root.appendingPathComponent("thumbs/\(hash).jpg") }
    private var richImagesDir: URL { root.appendingPathComponent("rich_images", isDirectory: true) }
    var richVideosDir: URL { root.appendingPathComponent("rich_videos", isDirectory: true) }

    func cacheRichImage(_ source: RichImageSource, compress: Bool = true, quality: Double = 0.88) -> String? {
        guard let raw = source.loadData(), !raw.isEmpty else { return nil }
        let prepared: (data: Data, ext: String)
        let srcExt = source.fileExtension.lowercased()
        if srcExt == "gif" {
            prepared = (raw, "gif")
        } else {
            prepared = Self.prepareImageForStorage(rawData: raw, compress: compress, quality: quality)
        }
        let digest = ClipPayload.hex(SHA256.hash(data: prepared.data))
        let dest = richImagesDir.appendingPathComponent("\(digest).\(prepared.ext)")
        if !fm.fileExists(atPath: dest.path) {
            do {
                try prepared.data.write(to: dest, options: .atomic)
            } catch {
                return source.localPath
            }
        }
        return dest.path
    }

    @discardableResult func attachMediaPath(_ path: String, toHash hash: String) throws -> Bool {
        try transaction {
            let rows = try query("SELECT id, paths FROM items WHERE hash=? AND kind='text'", [.str(hash)]) {
                ($0.num(0), $0.str(1))
            }
            guard let (itemID, rawPaths) = rows.first else { return false }
            var paths = (try? JSONDecoder().decode([String].self, from: Data(rawPaths.utf8))) ?? []
            if paths.contains(path) { return false }
            paths.append(path)
            let encoded = String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)
            try run("UPDATE items SET paths=? WHERE id=?", [.str(encoded), .num(itemID)])
            return true
        }
    }

    @discardableResult func backfillRecentRichImages(
        limit: Int = 40,
        compress: Bool = true,
        quality: Double = 0.88,
        sdkStorageRoots: [URL]? = nil,
        videoSearchDirs: [URL]? = nil
    ) -> Int {
        lock.lock()
        let candidates = (try? query(
            "SELECT id, html FROM items WHERE kind='text' AND paths='[]' AND html IS NOT NULL ORDER BY time DESC LIMIT ?",
            [.num(Int64(limit))]
        ) { ($0.num(0), $0.blob(1)) }) ?? []
        lock.unlock()
        var updated = 0
        for (itemID, htmlData) in candidates {
            guard let htmlData else { continue }
            let blocks = RichMediaExtractor.extractBlocks(
                html: htmlData, plainText: "", fallbackImagePaths: [],
                sdkStorageRoots: sdkStorageRoots, videoSearchDirs: videoSearchDirs
            )
            var cached: [String] = []
            for block in blocks {
                switch block {
                case .image(let img):
                    if let p = cacheRichImage(img, compress: compress, quality: quality), !cached.contains(p) {
                        cached.append(p)
                    }
                case .video(let vid):
                    if let vp = vid.localPath, !cached.contains(vp) {
                        cached.append(vp)
                    }
                    if let cover = vid.coverPath {
                        let coverSrc = RichImageSource(
                            localPath: cover, inlineData: nil,
                            fileExtension: URL(fileURLWithPath: cover).pathExtension.lowercased(),
                            dedupKey: "cover:\(cover)"
                        )
                        if let cp = cacheRichImage(coverSrc, compress: compress, quality: quality), !cached.contains(cp) {
                            cached.append(cp)
                        }
                    }
                case .text:
                    break
                }
            }
            guard !cached.isEmpty,
                let encoded = try? JSONEncoder().encode(cached),
                let pathsJSON = String(data: encoded, encoding: .utf8)
            else { continue }
            lock.lock()
            let ok = (try? run("UPDATE items SET paths=? WHERE id=? AND paths='[]'", [.str(pathsJSON), .num(itemID)])) != nil
            lock.unlock()
            if ok { updated += 1 }
        }
        return updated
    }

    private static func hasRealTransparency(_ cg: CGImage) -> Bool {
        let info = cg.alphaInfo
        switch info {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        let side = 64
        let w = min(side, max(1, cg.width))
        let h = min(side, max(1, cg.height))
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let ctx = CGContext(
                data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return true }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        for i in stride(from: 3, to: pixels.count, by: 4) {
            if pixels[i] < 250 { return true }
        }
        return false
    }

    static func prepareImageForStorage(rawPNG: Data, compress: Bool, quality: Double) -> (data: Data, ext: String) {
        prepareImageForStorage(rawData: rawPNG, compress: compress, quality: quality)
    }

    static func prepareImageForStorage(rawData: Data, compress: Bool, quality: Double) -> (data: Data, ext: String) {
        guard let src = CGImageSourceCreateWithData(rawData as CFData, nil) else {
            return (rawData, "png")
        }
        let sourceType = CGImageSourceGetType(src) as String?
        if sourceType == UTType.jpeg.identifier {
            return (rawData, "jpg")
        }
        let isPNG = sourceType == UTType.png.identifier
        if isPNG && (!compress || rawData.count < 200 * 1024) {
            return (rawData, "png")
        }
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return (rawData, isPNG ? "png" : "jpg")
        }
        let opaque = !hasRealTransparency(cg)
        if compress && opaque {
            let out = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) {
                let q = min(0.96, max(0.60, quality))
                CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
                if CGImageDestinationFinalize(dest) {
                    let jpg = out as Data
                    if !isPNG || jpg.count < Int(Double(rawData.count) * 0.85) {
                        return (jpg, "jpg")
                    }
                }
            }
        }
        if isPNG {
            return (rawData, "png")
        }
        if let pngData = try? QRCodeHelper.png(cg) {
            return (pngData, "png")
        }
        return (rawData, "png")
    }
    static func scaled(_ url: URL, limit: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }
    func releaseThumbnails() { thumbs.removeAllObjects() }

    func thumbnail(_ hash: String, originalDimension: Int) -> NSImage? {
        if let image = thumbs.object(forKey: hash as NSString) { return image }
        var cached = Self.scaled(thumbURL(hash), limit: 480)
        if cached.map({ max($0.width, $0.height) < min(480, originalDimension) }) ?? true,
           (try? makeThumb(hash)) != nil {
            cached = Self.scaled(thumbURL(hash), limit: 480)
        }
        guard let cg = cached else { return nil }
        let image = NSImage(cgImage: cg, size: .zero)
        thumbs.setObject(image, forKey: hash as NSString, cost: cg.bytesPerRow * cg.height)
        return image
    }
    private func makeThumb(_ hash: String) throws {
        let data = NSMutableData()
        guard let cg = Self.scaled(imageURL(hash), limit: 480),
            let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw ClipError("无法创建图片缩略图") }
        CGImageDestinationAddImage(dest, cg, nil)
        if !CGImageDestinationFinalize(dest) { throw ClipError("无法保存缩略图") }
        try (data as Data).write(to: thumbURL(hash), options: .atomic)
    }
    private func insert(_ p: ClipPayload) throws {
        let paths = String(decoding: try JSONEncoder().encode(p.files), as: UTF8.self)
        let preview: String
        switch p.kind {
        case .image: preview = "图片"
        case .text:
            let compact = String(p.body.prefix(130)).replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            preview = compact.isEmpty && !p.files.isEmpty ? "图文（\(p.files.count) 张图片）" : String(p.body.prefix(130)).replacingOccurrences(of: "\n", with: " ")
        case .file: preview = p.files.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "、")
        }
        try run(
            "INSERT INTO items(\(columns),preview,paste_count,note) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            [
                .str(p.hash), .str(p.kind.rawValue), .str(p.body), .str(paths), .blob(p.rtf), .blob(p.html),
                .real(p.time.timeIntervalSince1970), .str(p.app), .str(p.bundle), .num(Int64(p.bytes)),
                .num(Int64(p.width)), .num(Int64(p.height)), .str(p.ocr), .str(p.qr), .flag(p.favorite),
                .flag(p.pinned), .str(preview), .num(max(0, p.pasteCount ?? 0)), .str(p.note),
            ])
    }
    @discardableResult func capture(
        _ p: ClipPayload,
        png: Data? = nil,
        recognizeText: Bool? = nil,
        compressImages: Bool = false,
        compressionQuality: Double = 0.88
    ) throws -> Bool {
        try transaction {
            if try id(p.hash) != nil {
                try run(
                    "UPDATE items SET time=?,app=?,bundle=? WHERE hash=?",
                    [.real(p.time.timeIntervalSince1970), .str(p.app), .str(p.bundle), .str(p.hash)])
                return false
            }
            if p.kind == .image {
                guard let png else { throw ClipError("图片数据缺失") }
                let prepared = Self.prepareImageForStorage(rawPNG: png, compress: compressImages, quality: compressionQuality)
                var stored = p
                stored.bytes = prepared.data.count
                try prepared.data.write(to: imageURL(p.hash, ext: prepared.ext), options: .atomic)
                do {
                    try makeThumb(p.hash)
                    try insert(stored)
                    if let recognizeText {
                        try run("INSERT INTO recognition_queue VALUES(?,?)", [.str(p.hash), .flag(recognizeText)])
                    }
                } catch {
                    discardMedia(p.hash)
                    throw error
                }
            } else {
                try insert(p)
            }
            return true
        }
    }
    func indexImage(_ hash: String, ocr: String, qr: String) throws {
        try transaction {
            try run("UPDATE items SET ocr=?,qr=? WHERE hash=?", [.str(ocr), .str(qr), .str(hash)])
            try run("DELETE FROM recognition_queue WHERE hash=?", [.str(hash)])
        }
    }
    func pendingRecognition() throws -> [(String, Bool)] {
        try query("SELECT hash,ocr FROM recognition_queue") { ($0.str(0), $0.num(1) != 0) }
    }
    func count() throws -> Int { Int(try query("SELECT count(*) FROM items") { $0.num(0) }.first ?? 0) }
    func fetch(
        query text: String = "",
        category: Category = .all,
        source: SourceFilter = .all,
        limit: Int = 300,
        offset: Int = 0
    ) throws -> [ClipboardItem] {
        let q = QueryFilter(text)
        var whereSQL = ["1"]
        var values: [Value] = []
        let effectiveSource = q.source != .all ? q.source : source
        switch effectiveSource {
        case .all: break
        case .local:
            whereSQL.append("bundle<>?")
            values.append(.str(Self.remoteBundleID))
        case .phone:
            whereSQL.append("bundle=?")
            values.append(.str(Self.remoteBundleID))
        }
        if !q.kinds.isEmpty {
            whereSQL.append("kind IN (" + q.kinds.map { _ in "?" }.joined(separator: ",") + ")")
            values += q.kinds.map(Value.str)
        }
        if q.favorites { whereSQL.append("fav=1") }
        if q.pins { whereSQL.append("pin=1") }
        for name in q.apps {
            whereSQL.append("(instr(lower(app),lower(?)) OR instr(lower(bundle),lower(?)))")
            values += [.str(name), .str(name)]
        }
        switch category {
        case .all: break
        case .favorite: whereSQL.append("fav=1")
        case .kind(let k):
            whereSQL.append("kind=?")
            values.append(.str(k.rawValue))
        case .group(let id):
            whereSQL.append("id IN (SELECT item FROM membership WHERE board=?)")
            values.append(.str(id))
        }
        for term in q.terms {
            if term.unicodeScalars.count >= 3 {
                whereSQL.append("id IN (SELECT rowid FROM search WHERE search MATCH ?)")
                values.append(.str("\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\""))
            } else {
                whereSQL.append(
                    "(instr(lower(body),lower(?)) OR instr(lower(ocr),lower(?)) OR instr(lower(paths),lower(?)) OR instr(lower(qr),lower(?)) OR instr(lower(note),lower(?)))"
                )
                values += Array(repeating: .str(term), count: 5)
            }
        }
        return try query(
            """
            SELECT id,hash,kind,preview,time,app,fav,pin,bytes,width,height,note,paths FROM items WHERE
            \(whereSQL.joined(separator:" AND ")) ORDER BY pin DESC,time DESC,id DESC LIMIT ? OFFSET ?
            """, values + [.num(Int64(limit)), .num(Int64(offset))]
        ) { r in
            let kind = ClipKind(rawValue: r.str(2)) ?? .text
            let rawPaths = r.str(12)
            let decodedPaths: [String]
            if rawPaths != "[]" && !rawPaths.isEmpty {
                decodedPaths = (try? JSONDecoder().decode([String].self, from: Data(rawPaths.utf8))) ?? []
            } else {
                decodedPaths = []
            }
            let firstPath = kind == .file ? decodedPaths.first : nil
            let richCount = kind == .text ? decodedPaths.count : 0
            let firstRichPath = kind == .text ? decodedPaths.first : nil
            return ClipboardItem(
                id: r.num(0), hash: r.str(1), kind: kind,
                preview: r.str(3), time: Date(timeIntervalSince1970: sqlite3_column_double(r.s, 4)), app: r.str(5),
                favorite: r.num(6) != 0, pinned: r.num(7) != 0, bytes: Int(r.num(8)), width: Int(r.num(9)),
                height: Int(r.num(10)), note: r.str(11), firstFilePath: firstPath,
                richImageCount: richCount, firstRichImagePath: firstRichPath)
        }
    }
    private func id(_ hash: String) throws -> Int64? {
        try query("SELECT id FROM items WHERE hash=?", [.str(hash)]) { $0.num(0) }.first
    }
    func payload(_ id: Int64) throws -> ClipPayload {
        lock.lock()
        defer { lock.unlock() }
        guard
            var p = try query(
                "SELECT \(columns),paste_count,note FROM items WHERE id=?", [.num(id)],
                { r in
                    ClipPayload(
                        hash: r.str(0), kind: ClipKind(rawValue: r.str(1)) ?? .text, body: r.str(2),
                        files: try JSONDecoder().decode([String].self, from: Data(r.str(3).utf8)), rtf: r.blob(4),
                        html: r.blob(5),
                        time: Date(timeIntervalSince1970: sqlite3_column_double(r.s, 6)), app: r.str(7),
                        bundle: r.str(8),
                        bytes: Int(r.num(9)), width: Int(r.num(10)), height: Int(r.num(11)), ocr: r.str(12),
                        qr: r.str(13),
                        favorite: r.num(14) != 0, pinned: r.num(15) != 0, pasteCount: r.num(16), note: r.str(17))
                }
            ).first
        else { throw ClipError("该记录已移除") }
        p.groups = try query("SELECT board FROM membership WHERE item=?", [.num(id)]) { $0.str(0) }
        return p
    }
    func incrementPasteCount(_ id: Int64) throws {
        try run("UPDATE items SET paste_count=paste_count+1 WHERE id=?", [.num(id)])
    }
    func incrementPasteCounts(_ ids: [Int64]) throws {
        try transaction { for id in Set(ids) { try incrementPasteCount(id) } }
    }
    func toggle(_ id: Int64, pin: Bool) throws {
        let column = pin ? "pin" : "fav"
        try run("UPDATE items SET \(column)=1-\(column) WHERE id=?", [.num(id)])
    }
    @discardableResult func edit(hash: String, text: String) throws -> Int64 {
        try transaction {
            guard let id = try id(hash) else { throw ClipError("该记录已移除") }
            return try editInTransaction(id, text: text)
        }
    }
    func updateNote(hash: String, note: String) throws {
        try transaction {
            guard let id = try id(hash) else { throw ClipError("该记录已移除") }
            try updateNote(id, note: note)
        }
    }
    func updateNote(_ id: Int64, note: String) throws {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = try query("UPDATE items SET note=? WHERE id=? RETURNING id", [.str(trimmed), .num(id)]) { $0.num(0) }
        guard !updated.isEmpty else { throw ClipError("该记录已移除") }
    }
    @discardableResult func edit(_ id: Int64, text: String) throws -> Int64 {
        try transaction {
            try editInTransaction(id, text: text)
        }
    }
    private func editInTransaction(_ id: Int64, text: String) throws -> Int64 {
        let currentRows = try query(
            "SELECT fav,pin,paste_count,note,time FROM items WHERE id=? AND kind='text'",
            [.num(id)]
        ) { ($0.num(0), $0.num(1), $0.num(2), $0.str(3), sqlite3_column_double($0.s, 4)) }
        guard let current = currentRows.first else {
            throw ClipError("该记录已移除")
        }
        let p = ClipPayload.text(text, app: "", bundle: "")
        let existingRows = try query("SELECT id,note FROM items WHERE hash=?", [.str(p.hash)]) { ($0.num(0), $0.str(1)) }
        if let existing = existingRows.first, existing.0 != id {
            let targetId = existing.0
            try run(
                """
                UPDATE items
                SET fav=max(fav,?), pin=max(pin,?), paste_count=paste_count+?, time=max(time,?)
                WHERE id=?
                """,
                [.num(current.0), .num(current.1), .num(current.2), .real(current.4), .num(targetId)]
            )
            if existing.1.isEmpty && !current.3.isEmpty {
                try run("UPDATE items SET note=? WHERE id=?", [.str(current.3), .num(targetId)])
            }
            try run(
                "INSERT OR IGNORE INTO membership(item,board) SELECT ?,board FROM membership WHERE item=?",
                [.num(targetId), .num(id)]
            )
            try run("DELETE FROM items WHERE id=?", [.num(id)])
            return targetId
        }
        try run(
            "UPDATE items SET hash=?,body=?,preview=?,bytes=?,paths='[]',rtf=NULL,html=NULL WHERE id=? AND kind='text'",
            [
                .str(p.hash), .str(text), .str(String(text.prefix(130)).replacingOccurrences(of: "\n", with: " ")),
                .num(Int64(p.bytes)), .num(id),
            ])
        return id
    }
    func groups() throws -> [PinboardGroup] {
        try query("SELECT id,name FROM boards ORDER BY name COLLATE NOCASE") {
            PinboardGroup(id: $0.str(0), name: $0.str(1))
        }
    }
    func saveGroup(_ name: String, id: String?) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ClipError("请输入分组名称") }
        if let id {
            try run("UPDATE boards SET name=? WHERE id=?", [.str(name), .str(id)])
        } else {
            try run("INSERT INTO boards VALUES(?,?)", [.str(UUID().uuidString), .str(name)])
        }
    }
    func removeGroup(_ id: String) throws { try run("DELETE FROM boards WHERE id=?", [.str(id)]) }
    func assign(_ item: Int64, group: String, include: Bool) throws {
        try run(
            include
                ? "INSERT OR IGNORE INTO membership(item,board) VALUES(?,?)"
                : "DELETE FROM membership WHERE item=? AND board=?", [.num(item), .str(group)])
    }
    struct StorageUsage {
        let totalBytes: Int64
        let imagesBytes: Int64
        let dbBytes: Int64
        let imageCount: Int
        let textCount: Int
        let fileCount: Int
        let pngCount: Int
        let remoteCount: Int
        let remoteProtectedCount: Int
        let remoteBytes: Int64
    }

    struct CleanReport {
        let deletedCount: Int
        let freedBytes: Int64
    }

    static var lanTransferDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent("超级剪贴板互传", isDirectory: true)
            .standardizedFileURL
    }

    private func isInsideLanTransferDir(_ path: String) -> Bool {
        let dirPath = Self.lanTransferDirectory.path
        let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
        return candidate.hasPrefix(dirPath + "/")
    }

    private func directoryBytes(_ dir: URL) -> Int64 {
        guard let it = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var sum: Int64 = 0
        for case let url as URL in it {
            if let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                v.isRegularFile == true, let sz = v.fileSize
            {
                sum += Int64(sz)
            }
        }
        return sum
    }

    private func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    func storageUsage() -> StorageUsage {
        let imagesDir = root.appendingPathComponent("images")
        let thumbsDir = root.appendingPathComponent("thumbs")
        let imgBytes = directoryBytes(imagesDir) + directoryBytes(thumbsDir) + directoryBytes(richImagesDir)
            + directoryBytes(richVideosDir)
        let dbBytes =
            fileSize(root.appendingPathComponent("history.sqlite"))
            + fileSize(root.appendingPathComponent("history.sqlite-wal"))
            + fileSize(root.appendingPathComponent("history.sqlite-shm"))
        var pngCount = 0
        if let files = try? fm.contentsOfDirectory(atPath: imagesDir.path) {
            pngCount = files.filter { $0.hasSuffix(".png") }.count
        }
        var counts: [String: Int] = [:]
        lock.lock()
        let rows = (try? query("SELECT kind, COUNT(*) FROM items GROUP BY kind") { ($0.str(0), Int($0.num(1))) }) ?? []
        let remoteRows = (try? query(
            """
            SELECT hash, kind, bytes, paths,
                   (fav=1 OR pin=1 OR EXISTS (SELECT 1 FROM membership WHERE item=items.id)) AS protected
            FROM items WHERE bundle=?
            """,
            [.str(Self.remoteBundleID)]
        ) { ($0.str(0), $0.str(1), $0.num(2), $0.str(3), $0.num(4) != 0) }) ?? []
        lock.unlock()
        for (k, c) in rows { counts[k] = c }

        var remoteProtected = 0
        var remoteBytes: Int64 = 0
        for (hash, kind, bytes, pathsRaw, isProtected) in remoteRows {
            if isProtected { remoteProtected += 1 }
            if kind == "image" {
                let diskCost = fileSize(imageURL(hash)) + fileSize(thumbURL(hash))
                remoteBytes += diskCost > 0 ? diskCost : max(0, bytes)
            } else if kind == "file",
                let paths = try? JSONDecoder().decode([String].self, from: Data(pathsRaw.utf8))
            {
                for p in paths where isInsideLanTransferDir(p) {
                    remoteBytes += fileSize(URL(fileURLWithPath: p))
                }
            } else {
                remoteBytes += max(0, bytes)
            }
        }
        return StorageUsage(
            totalBytes: imgBytes + dbBytes,
            imagesBytes: imgBytes,
            dbBytes: dbBytes,
            imageCount: counts["image"] ?? 0,
            textCount: counts["text"] ?? 0,
            fileCount: counts["file"] ?? 0,
            pngCount: pngCount,
            remoteCount: remoteRows.count,
            remoteProtectedCount: remoteProtected,
            remoteBytes: remoteBytes
        )
    }

    private func discardMedia(_ hash: String) {
        thumbs.removeObject(forKey: hash as NSString)
        for ext in ["png", "jpg", "heic"] {
            try? fm.removeItem(at: imageURL(hash, ext: ext))
        }
        try? fm.removeItem(at: thumbURL(hash))
    }
    func delete(_ ids: [Int64]) throws {
        guard !ids.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var removed: [String] = []
        try transaction {
            for id in ids {
                removed += try query("SELECT hash FROM items WHERE id=? AND kind='image'", [.num(id)]) { $0.str(0) }
                try run("DELETE FROM items WHERE id=?", [.num(id)])
            }
        }
        removed.forEach(discardMedia)
    }

    private func sweepOrphanMedia() -> Int64 {
        lock.lock()
        let validHashes = Set((try? query("SELECT hash FROM items WHERE kind='image'") { $0.str(0) }) ?? [])
        let richPathsRaw = (try? query("SELECT paths FROM items WHERE kind='text' AND paths<>'[]'") { $0.str(0) }) ?? []
        lock.unlock()
        var validRichFiles = Set<String>()
        for raw in richPathsRaw {
            if let paths = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) {
                for p in paths { validRichFiles.insert(URL(fileURLWithPath: p).lastPathComponent) }
            }
        }
        var freed: Int64 = 0
        for sub in ["images", "thumbs"] {
            let dir = root.appendingPathComponent(sub)
            guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
                continue
            }
            for url in urls {
                let stem = url.deletingPathExtension().lastPathComponent
                if !validHashes.contains(stem) {
                    freed += fileSize(url)
                    try? fm.removeItem(at: url)
                }
            }
        }
        for dir in [richImagesDir, richVideosDir] {
            if let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for url in urls {
                    if !validRichFiles.contains(url.lastPathComponent) {
                        freed += fileSize(url)
                        try? fm.removeItem(at: url)
                    }
                }
            }
        }
        return freed
    }

    @discardableResult func clean(days: Int, maxStorageMB: Int = 0) throws -> CleanReport {
        let beforeBytes = storageUsage().totalBytes
        var totalDeleted = 0

        if days > 0 {
            lock.lock()
            let expiredIds = try query(
                "SELECT id FROM items WHERE fav=0 AND pin=0 AND time<? AND NOT EXISTS (SELECT 1 FROM membership WHERE item=items.id)",
                [.real(Date().addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970)]
            ) { $0.num(0) }
            lock.unlock()
            if !expiredIds.isEmpty {
                try delete(expiredIds)
                totalDeleted += expiredIds.count
            }
        }

        _ = sweepOrphanMedia()

        if maxStorageMB > 0 {
            let limitBytes = Int64(maxStorageMB) * 1024 * 1024
            var currentBytes = storageUsage().totalBytes
            if currentBytes > limitBytes {
                let targetBytes = Int64(Double(limitBytes) * 0.85)

                // Phase 1: Evict oldest unprotected images first (95%+ of disk usage)
                lock.lock()
                let imgCandidates = try query(
                    "SELECT id, hash FROM items WHERE kind='image' AND fav=0 AND pin=0 AND NOT EXISTS (SELECT 1 FROM membership WHERE item=items.id) ORDER BY time ASC"
                ) { ($0.num(0), $0.str(1)) }
                lock.unlock()

                var toDelete: [Int64] = []
                for (id, hash) in imgCandidates {
                    if currentBytes <= targetBytes { break }
                    let diskCost = fileSize(imageURL(hash)) + fileSize(thumbURL(hash))
                    toDelete.append(id)
                    currentBytes -= max(diskCost, 1024)
                }
                if !toDelete.isEmpty {
                    try delete(toDelete)
                    totalDeleted += toDelete.count
                }

                // Phase 2: If still above target, evict oldest unprotected non-image records
                currentBytes = storageUsage().totalBytes
                if currentBytes > targetBytes {
                    lock.lock()
                    let otherCandidates = try query(
                        "SELECT id, bytes FROM items WHERE kind<>'image' AND fav=0 AND pin=0 AND NOT EXISTS (SELECT 1 FROM membership WHERE item=items.id) ORDER BY time ASC"
                    ) { ($0.num(0), $0.num(1)) }
                    lock.unlock()

                    var otherDelete: [Int64] = []
                    for (id, bytes) in otherCandidates {
                        if currentBytes <= targetBytes { break }
                        otherDelete.append(id)
                        currentBytes -= max(bytes, 512)
                    }
                    if !otherDelete.isEmpty {
                        try delete(otherDelete)
                        totalDeleted += otherDelete.count
                    }
                }
            }
        }

        if totalDeleted > 0 {
            lock.lock()
            try? run("PRAGMA wal_checkpoint(TRUNCATE)")
            if totalDeleted >= 50 {
                try? run("VACUUM")
            }
            lock.unlock()
        }

        let afterBytes = storageUsage().totalBytes
        return CleanReport(deletedCount: totalDeleted, freedBytes: max(0, beforeBytes - afterBytes))
    }

    @discardableResult func cleanRemoteItems(includeProtected: Bool) throws -> CleanReport {
        let beforeBytes = storageUsage().totalBytes
        let filterSQL = includeProtected
            ? "bundle=?"
            : "bundle=? AND fav=0 AND pin=0 AND NOT EXISTS (SELECT 1 FROM membership WHERE item=items.id)"

        lock.lock()
        let targets = try query(
            "SELECT id, kind, paths FROM items WHERE \(filterSQL)",
            [.str(Self.remoteBundleID)]
        ) { ($0.num(0), $0.str(1), $0.str(2)) }
        lock.unlock()

        guard !targets.isEmpty else {
            return CleanReport(deletedCount: 0, freedBytes: 0)
        }

        let ids = targets.map { $0.0 }
        try delete(ids)

        var deletedTransferBytes: Int64 = 0
        for (_, kind, pathsRaw) in targets where kind == "file" {
            if let paths = try? JSONDecoder().decode([String].self, from: Data(pathsRaw.utf8)) {
                for p in paths where isInsideLanTransferDir(p) {
                    let url = URL(fileURLWithPath: p)
                    deletedTransferBytes += fileSize(url)
                    try? fm.removeItem(at: url)
                }
            }
        }

        _ = sweepOrphanMedia()
        lock.lock()
        try? run("PRAGMA wal_checkpoint(TRUNCATE)")
        if ids.count >= 30 {
            try? run("VACUUM")
        }
        lock.unlock()

        let afterBytes = storageUsage().totalBytes
        let freed = max(0, beforeBytes - afterBytes) + deletedTransferBytes
        return CleanReport(deletedCount: ids.count, freedBytes: freed)
    }

    func compressExistingImages(quality: Double) throws -> (converted: Int, savedBytes: Int64) {
        lock.lock()
        let rows = try query("SELECT id, hash FROM items WHERE kind='image'") { ($0.num(0), $0.str(1)) }
        lock.unlock()

        var converted = 0
        var savedBytes: Int64 = 0
        for (id, hash) in rows {
            autoreleasepool {
                let pngURL = imageURL(hash, ext: "png")
                guard fm.fileExists(atPath: pngURL.path),
                    let raw = try? Data(contentsOf: pngURL, options: .mappedIfSafe),
                    raw.count >= 200 * 1024
                else { return }
                let prepared = Self.prepareImageForStorage(rawPNG: raw, compress: true, quality: quality)
                guard prepared.ext == "jpg" else { return }
                let jpgURL = imageURL(hash, ext: "jpg")
                do {
                    try prepared.data.write(to: jpgURL, options: .atomic)
                    try fm.removeItem(at: pngURL)
                    lock.lock()
                    try? run("UPDATE items SET bytes=? WHERE id=?", [.num(Int64(prepared.data.count)), .num(id)])
                    lock.unlock()
                    converted += 1
                    savedBytes += Int64(raw.count - prepared.data.count)
                } catch {
                    try? fm.removeItem(at: jpgURL)
                }
            }
        }
        return (converted, savedBytes)
    }

    private struct Manifest: Codable {
        let version: Int
        let groups: [PinboardGroup]
        let settings: Preferences
        let count: Int
    }
    func backup(to url: URL, settings: Preferences) throws {
        lock.lock()
        defer { lock.unlock() }
        let stage = url.deletingLastPathComponent().appendingPathComponent(".clip-\(UUID().uuidString)")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let ids = try query("SELECT id FROM items ORDER BY id") { $0.num(0) }
        let encoder = JSONEncoder()
        try encoder.encode(Manifest(version: 1, groups: try groups(), settings: settings, count: ids.count)).write(
            to: stage.appendingPathComponent("manifest.json"))
        for (index, id) in ids.enumerated() {
            try autoreleasepool {
                let p = try payload(id)
                try encoder.encode(p).write(to: stage.appendingPathComponent("\(index).json"))
                if p.kind == .image {
                    let src = imageURL(p.hash)
                    let ext = src.pathExtension.isEmpty ? "png" : src.pathExtension
                    try fm.copyItem(at: src, to: stage.appendingPathComponent("\(p.hash).\(ext)"))
                }
            }
        }
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: stage)
        } else {
            try fm.moveItem(at: stage, to: url)
        }
    }
    func restore(from url: URL) throws -> Preferences {
        func entry(_ name: String) throws -> URL {
            let file = url.appendingPathComponent(name)
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true && info.isSymbolicLink != true else { throw ClipError("备份文件无效") }
            return file
        }
        let decoder = JSONDecoder()
        let m = try decoder.decode(Manifest.self, from: Data(contentsOf: entry("manifest.json")))
        guard m.version == 1, m.count >= 0 else { throw ClipError("不支持此备份版本") }
        var installed: [String] = []
        lock.lock()
        defer { lock.unlock() }
        do {
            try transaction {
                var mapped: [String: String] = [:]
                for g in m.groups {
                    if let existing = try query(
                        "SELECT id FROM boards WHERE id=? OR name=? ORDER BY id=? DESC LIMIT 1",
                        [.str(g.id), .str(g.name), .str(g.id)], { $0.str(0) }
                    ).first {
                        mapped[g.id] = existing
                    } else {
                        let id = g.id
                        try run("INSERT INTO boards VALUES(?,?)", [.str(id), .str(g.name)])
                        mapped[g.id] = id
                    }
                }
                for n in 0..<m.count {
                    try autoreleasepool {
                        var p = try decoder.decode(ClipPayload.self, from: Data(contentsOf: entry("\(n).json")))
                        p.note = p.note.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard p.hash.utf8.count == 64,
                            p.hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                        else { throw ClipError("备份摘要无效") }
                        if try id(p.hash) == nil {
                            if p.kind == .image {
                                if let jpgURL = try? entry("\(p.hash).jpg") {
                                    let data = try Data(contentsOf: jpgURL, options: .mappedIfSafe)
                                    guard CGImageSourceCreateWithData(data as CFData, nil) != nil else {
                                        throw ClipError("备份图片损坏")
                                    }
                                    try data.write(to: imageURL(p.hash, ext: "jpg"), options: .atomic)
                                } else {
                                    let data = try Data(contentsOf: entry("\(p.hash).png"), options: .mappedIfSafe)
                                    guard ClipPayload.hex(SHA256.hash(data: data)) == p.hash else {
                                        throw ClipError("备份图片校验失败")
                                    }
                                    try data.write(to: imageURL(p.hash, ext: "png"), options: .atomic)
                                }
                                installed.append(p.hash)
                                try makeThumb(p.hash)
                            }
                            try insert(p)
                        } else {
                            let time = Value.real(p.time.timeIntervalSince1970)
                            try run(
                                """
                                UPDATE items SET paste_count=max(paste_count,?),fav=max(fav,?),pin=max(pin,?),app=CASE WHEN time<? THEN ? ELSE app END,
                                  bundle=CASE WHEN time<? THEN ? ELSE bundle END,time=max(time,?) WHERE hash=?
                                """,
                                [
                                    .num(p.pasteCount ?? 0), .flag(p.favorite), .flag(p.pinned), time, .str(p.app), time, .str(p.bundle), time,
                                    .str(p.hash),
                                ])
                            if !p.note.isEmpty {
                                try run("UPDATE items SET note=? WHERE hash=? AND note<>?", [.str(p.note), .str(p.hash), .str(p.note)])
                            }
                            if p.kind == .image && (!p.ocr.isEmpty || !p.qr.isEmpty) {
                                try run(
                                    """
                                    UPDATE items SET ocr=CASE WHEN ocr='' THEN ? ELSE ocr END,
                                      qr=CASE WHEN qr='' THEN ? ELSE qr END WHERE hash=? AND (ocr='' OR qr='')
                                    """, [.str(p.ocr), .str(p.qr), .str(p.hash)])
                            }
                        }
                        guard let item = try id(p.hash) else { throw ClipError("恢复记录失败") }
                        for g in p.groups { if let group = mapped[g] { try assign(item, group: group, include: true) } }
                    }
                }
            }
        } catch {
            installed.forEach(discardMedia)
            throw error
        }
        var prefs = m.settings
        prefs.opacity = min(1, max(0.1, prefs.opacity))
        return prefs
    }
}

enum StatsRange: String, CaseIterable {
    case today = "今日", week = "近 7 天", month = "近 30 天", all = "全部"

    var days: Int? {
        switch self {
        case .today: return 1
        case .week: return 7
        case .month: return 30
        case .all: return nil
        }
    }
}

enum StatsContent: String, CaseIterable {
    case text = "文本", link = "链接", image = "图片", file = "文件"
}

struct StatisticsSnapshot {
    struct Frequency: Identifiable {
        let name: String
        let count: Int
        var id: String { name }
    }
    struct Volume {
        var count = 0
        var bytes: Int64 = 0
    }
    struct Reuse: Identifiable {
        let id: Int64
        let preview: String
        let note: String
        let kind: ClipKind
        let count: Int
        let favorite: Bool
        var boards = Set<String>()
    }
    var total = 0
    var characters = 0
    var favorites = 0
    var pinned = 0
    var volumes: [StatsContent: Volume] = [:]
    var words: [Frequency] = []
    var apps: [Frequency] = []
    var dates: [Date]
    var daily: [Int]
    var hours = Array(repeating: 0, count: 24)
    var reuse: [Reuse] = []
    var boards: [PinboardGroup] = []
}

extension DatabaseManager {
    // A separate WAL reader keeps history search and capture responsive even during tokenization.
    nonisolated func statistics(_ range: StatsRange, now: Date = Date()) async throws -> StatisticsSnapshot {
        try Task.checkCancellation()
        var reader: OpaquePointer?
        let status = sqlite3_open_v2(root.appendingPathComponent("history.sqlite").path, &reader, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(reader) }
        guard status == SQLITE_OK else { throw ClipError("无法读取统计数据") }
        sqlite3_busy_timeout(reader, 5000)
        try visitRows(reader, "BEGIN") { _ in }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let length = range.days ?? 30
        let dates = (0..<length).compactMap { calendar.date(byAdding: .day, value: $0 + 1 - length, to: today) }
        var snapshot = StatisticsSnapshot(dates: dates, daily: Array(repeating: 0, count: dates.count))
        let dayIndex = Dictionary(uniqueKeysWithValues: dates.enumerated().map { ($1, $0) })
        let lower = range.days.flatMap { _ in dates.first }
        let condition = lower == nil ? "time<=?" : "time<=? AND time>=?"
        var bindings = [Value.real(now.timeIntervalSince1970)]
        if let lower { bindings.append(.real(lower.timeIntervalSince1970)) }
        var apps: [String: Int] = [:]
        var words: [String: Int] = [:]
        let tokenizer = NLTokenizer(unit: .word)

        try visitRows(reader, "SELECT kind,body,ocr,time,app,bytes,fav,pin,note FROM items WHERE \(condition)", bindings) { row in
            try Task.checkCancellation()
            try autoreleasepool {
                let body = row.str(1)
                let date = Date(timeIntervalSince1970: sqlite3_column_double(row.s, 3))
                let content: StatsContent
                switch ClipKind(rawValue: row.str(0)) {
                case .image: content = .image
                case .file: content = .file
                default:
                    content = body.webURL == nil ? .text : .link
                    snapshot.characters += body.count
                }
                snapshot.total += 1
                snapshot.favorites += Int(row.num(6))
                snapshot.pinned += Int(row.num(7))
                snapshot.volumes[content, default: .init()].count += 1
                snapshot.volumes[content, default: .init()].bytes += row.num(5)
                let app = row.str(4)
                if !app.isEmpty { apps[app, default: 0] += 1 }
                snapshot.hours[calendar.component(.hour, from: date)] += 1
                if let slot = dayIndex[calendar.startOfDay(for: date)] { snapshot.daily[slot] += 1 }

                for text in [body, row.str(2), row.str(8)] where !text.isEmpty {
                    tokenizer.string = text
                    tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { bounds, _ in
                        if Task.isCancelled { return false }
                        let word = text[bounds].lowercased()
                        if word.count >= 2, word.count <= 32, word.contains(where: \.isLetter),
                           !Self.stopwords.contains(word) { words[word, default: 0] += 1 }
                        return true
                    }
                    try Task.checkCancellation()
                }
            }
        }
        func ranked(_ counts: [String: Int], limit: Int) -> [StatisticsSnapshot.Frequency] {
            var result = counts.map { StatisticsSnapshot.Frequency(name: $0.key, count: $0.value) }
            result.sort { a, b in
                if a.count == b.count { return a.name < b.name }
                return a.count > b.count
            }
            return Array(result.prefix(limit))
        }
        snapshot.apps = ranked(apps, limit: 8)
        snapshot.words = ranked(words, limit: 36)
        // 'time' is the schema's last capture/update timestamp and drives the history timeline.
        try visitRows(reader, """
            SELECT id,preview,kind,paste_count,fav,time AS updated_at,note FROM items
            WHERE paste_count>0 AND \(condition) ORDER BY paste_count DESC,updated_at DESC,id DESC LIMIT 10
            """, bindings) { row in
            snapshot.reuse.append(.init(id: row.num(0), preview: row.str(1), note: row.str(6), kind: ClipKind(rawValue: row.str(2)) ?? .text,
                                        count: Int(row.num(3)), favorite: row.num(4) != 0))
        }
        try visitRows(reader, "SELECT id,name FROM boards ORDER BY name COLLATE NOCASE") { row in
            snapshot.boards.append(.init(id: row.str(0), name: row.str(1)))
        }
        for i in snapshot.reuse.indices {
            try visitRows(reader, "SELECT board FROM membership WHERE item=?", [.num(snapshot.reuse[i].id)]) { row in
                snapshot.reuse[i].boards.insert(row.str(0))
            }
        }
        try visitRows(reader, "COMMIT") { _ in }
        return snapshot
    }

    private static let stopwords = Set("""
        的 了 是 在 我 有 和 就 不 人 都 一 一个 上 也 很 到 说 要 去 你 会 着 没有 看 好 自己 这
        那 这个 那个 这些 那些 以及 因为 所以 可以 我们 你们 他们 但是 如果 时候 已经 进行 对于
        the and for that with this from http https com www org net are was were have has had not you your
        our their they there here then than into out its can all but any as at be by if in is it of on or
        so to we an do he me my us will would about also which what when how only some more
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
