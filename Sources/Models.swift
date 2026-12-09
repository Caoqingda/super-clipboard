import AppKit
import Carbon
import Combine
import CryptoKit

struct ClipError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum ClipKind: String, Codable, CaseIterable {
    case text, image, file
    var symbol: String {
        switch self {
        case .text: return "text.alignleft"
        case .image: return "photo"
        case .file: return "doc"
        }
    }
}

struct ClipboardItem: Identifiable, Hashable {
    let id: Int64
    let hash: String
    let kind: ClipKind
    let preview: String
    let time: Date
    let app: String
    let favorite: Bool
    let pinned: Bool
    let bytes: Int
    let width: Int
    let height: Int
    let note: String
    let firstFilePath: String?
    let richImageCount: Int
    let firstRichImagePath: String?

    init(id: Int64, hash: String, kind: ClipKind, preview: String, time: Date, app: String,
         favorite: Bool, pinned: Bool, bytes: Int, width: Int, height: Int, note: String = "",
         firstFilePath: String? = nil, richImageCount: Int = 0, firstRichImagePath: String? = nil) {
        self.id = id
        self.hash = hash
        self.kind = kind
        self.preview = preview
        self.time = time
        self.app = app
        self.favorite = favorite
        self.pinned = pinned
        self.bytes = bytes
        self.width = width
        self.height = height
        self.note = note
        self.firstFilePath = firstFilePath
        self.richImageCount = richImageCount
        self.firstRichImagePath = firstRichImagePath
    }
}

struct ClipPayload: Codable {
    var hash: String
    var kind: ClipKind
    var body: String
    var files: [String] = []
    var rtf: Data?
    var html: Data?
    var time = Date()
    var app: String
    var bundle: String
    var bytes: Int
    var width = 0
    var height = 0
    var ocr = ""
    var qr = ""
    var favorite = false
    var pinned = false
    var pasteCount: Int64? // Absent in older backups.
    var groups: [String] = []
    var note = ""
    var plain: String { kind == .file ? files.joined(separator: "\n") : body }

    static func text(
        _ value: String, rtf: Data? = nil, html: Data? = nil, files: [String] = [], app: String, bundle: String
    ) -> Self {
        var digest = SHA256()
        var components: [Data] = [Data(value.utf8), rtf ?? Data(), html ?? Data()]
        if !files.isEmpty {
            components.append(Data(files.joined(separator: "\0").utf8))
        }
        for data in components {
            var length = UInt64(data.count).bigEndian
            withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }
            digest.update(data: data)
        }
        return Self(
            hash: hex(digest.finalize()), kind: .text, body: value, files: files, rtf: rtf, html: html,
            app: app, bundle: bundle, bytes: value.utf8.count)
    }
    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}

extension ClipPayload {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            hash: c.decode(String.self, forKey: .hash), kind: c.decode(ClipKind.self, forKey: .kind),
            body: c.decode(String.self, forKey: .body), files: c.decode([String].self, forKey: .files),
            rtf: c.decodeIfPresent(Data.self, forKey: .rtf), html: c.decodeIfPresent(Data.self, forKey: .html),
            time: c.decode(Date.self, forKey: .time), app: c.decode(String.self, forKey: .app),
            bundle: c.decode(String.self, forKey: .bundle), bytes: c.decode(Int.self, forKey: .bytes),
            width: c.decode(Int.self, forKey: .width), height: c.decode(Int.self, forKey: .height),
            ocr: c.decode(String.self, forKey: .ocr), qr: c.decode(String.self, forKey: .qr),
            favorite: c.decode(Bool.self, forKey: .favorite), pinned: c.decode(Bool.self, forKey: .pinned),
            pasteCount: c.decodeIfPresent(Int64.self, forKey: .pasteCount), groups: c.decode([String].self, forKey: .groups),
            note: c.decodeIfPresent(String.self, forKey: .note) ?? "")
    }
}

struct PinboardGroup: Identifiable, Hashable, Codable {
    var id: String
    var name: String
}

enum SourceFilter: String, CaseIterable, Hashable {
    case all
    case local
    case phone

    var label: String {
        switch self {
        case .all: return "全部来源"
        case .local: return "本机"
        case .phone: return "手机"
        }
    }

    var icon: String {
        switch self {
        case .all: return "laptopcomputer.and.iphone"
        case .local: return "laptopcomputer"
        case .phone: return "iphone"
        }
    }
}

enum Category: Hashable {
    case all
    case kind(ClipKind)
    case favorite
    case group(String)

    func label(in groups: [PinboardGroup]) -> String {
        switch self {
        case .all: return "全部"
        case .kind(.text): return "文本"
        case .kind(.image): return "图片"
        case .kind(.file): return "文件"
        case .favorite: return "收藏"
        case .group(let id): return groups.first(where: { $0.id == id })?.name ?? ""
        }
    }

    var storageKey: String {
        switch self {
        case .all: return "all"
        case .kind(let k): return "kind:\(k.rawValue)"
        case .favorite: return "favorite"
        case .group(let id): return "group:\(id)"
        }
    }

    static func defaultMovableTabs(groups: [PinboardGroup]) -> [Category] {
        [.kind(.text), .kind(.image), .kind(.file), .favorite] + groups.map { .group($0.id) }
    }

    static func orderedTabs(groups: [PinboardGroup], savedOrder: [String]) -> [Category] {
        let available = defaultMovableTabs(groups: groups)
        let byKey = Dictionary(uniqueKeysWithValues: available.map { ($0.storageKey, $0) })
        var ordered: [Category] = []
        var seen = Set<String>()
        for key in savedOrder {
            if let cat = byKey[key], seen.insert(key).inserted {
                ordered.append(cat)
            }
        }
        for cat in available where seen.insert(cat.storageKey).inserted {
            ordered.append(cat)
        }
        return [.all] + ordered
    }
}

struct QueryFilter {
    var kinds: [String] = []
    var apps: [String] = []
    var terms: [String] = []
    var favorites = false
    var pins = false
    var source: SourceFilter = .all
    init(_ query: String) {
        var parts: [String] = []
        var word = ""
        var quoted = false
        for char in query {
            if char == "\"" {
                quoted.toggle()
            } else if char.isWhitespace && !quoted {
                if !word.isEmpty {
                    parts.append(word)
                    word = ""
                }
            } else {
                word.append(char)
            }
        }
        if !word.isEmpty { parts.append(word) }
        for part in parts {
            let token = part.lowercased()
            if token.hasPrefix("type:"), let k = ClipKind(rawValue: String(token.dropFirst(5))) {
                kinds.append(k.rawValue)
            } else if token.hasPrefix("app:"), part.count > 4 {
                apps.append(String(part.dropFirst(4)))
            } else if token == "is:fav" {
                favorites = true
            } else if token == "is:pin" {
                pins = true
            } else if token == "from:phone" || token == "source:phone" || token == "from:mobile" {
                source = .phone
            } else if token == "from:local" || token == "source:local" || token == "from:mac" {
                source = .local
            } else {
                terms.append(part)
            }
        }
    }
}

struct LanSyncPeer: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var phoneToMac = true
    var macToPhone = false
    var lastSeen: Date = Date()
}

struct Preferences: Codable, Equatable {
    var nearCursor = false
    var stayOpen = false
    var hover = true
    var ocr = true
    var opacity = 0.94
    var hotCode: UInt32 = UInt32(kVK_ANSI_B)
    var hotMods: UInt32 = UInt32(cmdKey)
    var hotLabel = "⌘B"
    var excludedMonitor = ""
    var excludedHotkey = ""
    var retentionDays = 0
    var maxStorageMB = 10240
    var compressImages = true
    var imageCompressionQuality = 0.88
    var tabOrder: [String] = []
    var lanSyncEnabled = false
    var lanSyncPhoneToMac = true
    var lanSyncMacToPhone = false
    var lanSyncPort: UInt16 = 21980
    var lanSyncToken = ""
    var lanSyncDeviceId = ""
    var lanSyncPeers: [LanSyncPeer] = []
    var lanSyncRevokedPeerIds: [String] = []
    var smartRichPasteOnCmdV = true
    var autoFetchLarkVideos = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nearCursor = try c.decodeIfPresent(Bool.self, forKey: .nearCursor) ?? false
        stayOpen = try c.decodeIfPresent(Bool.self, forKey: .stayOpen) ?? false
        hover = try c.decodeIfPresent(Bool.self, forKey: .hover) ?? true
        ocr = try c.decodeIfPresent(Bool.self, forKey: .ocr) ?? true
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 0.94
        hotCode = try c.decodeIfPresent(UInt32.self, forKey: .hotCode) ?? UInt32(kVK_ANSI_B)
        hotMods = try c.decodeIfPresent(UInt32.self, forKey: .hotMods) ?? UInt32(cmdKey)
        hotLabel = try c.decodeIfPresent(String.self, forKey: .hotLabel) ?? "⌘B"
        excludedMonitor = try c.decodeIfPresent(String.self, forKey: .excludedMonitor) ?? ""
        excludedHotkey = try c.decodeIfPresent(String.self, forKey: .excludedHotkey) ?? ""
        retentionDays = try c.decodeIfPresent(Int.self, forKey: .retentionDays) ?? 0
        maxStorageMB = try c.decodeIfPresent(Int.self, forKey: .maxStorageMB) ?? 10240
        compressImages = try c.decodeIfPresent(Bool.self, forKey: .compressImages) ?? true
        imageCompressionQuality = try c.decodeIfPresent(Double.self, forKey: .imageCompressionQuality) ?? 0.88
        tabOrder = try c.decodeIfPresent([String].self, forKey: .tabOrder) ?? []
        lanSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .lanSyncEnabled) ?? false
        lanSyncPhoneToMac = try c.decodeIfPresent(Bool.self, forKey: .lanSyncPhoneToMac) ?? true
        lanSyncMacToPhone = try c.decodeIfPresent(Bool.self, forKey: .lanSyncMacToPhone) ?? false
        lanSyncPort = try c.decodeIfPresent(UInt16.self, forKey: .lanSyncPort) ?? 21980
        lanSyncToken = try c.decodeIfPresent(String.self, forKey: .lanSyncToken) ?? ""
        lanSyncDeviceId = try c.decodeIfPresent(String.self, forKey: .lanSyncDeviceId) ?? ""
        lanSyncPeers = try c.decodeIfPresent([LanSyncPeer].self, forKey: .lanSyncPeers) ?? []
        lanSyncRevokedPeerIds = try c.decodeIfPresent([String].self, forKey: .lanSyncRevokedPeerIds) ?? []
        smartRichPasteOnCmdV = try c.decodeIfPresent(Bool.self, forKey: .smartRichPasteOnCmdV) ?? true
        autoFetchLarkVideos = try c.decodeIfPresent(Bool.self, forKey: .autoFetchLarkVideos) ?? true
    }

    func excludes(_ list: String, app: NSRunningApplication?) -> Bool {
        let blocked = list.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        return [app?.bundleIdentifier, app?.localizedName].compactMap { $0?.lowercased() }.contains(
            where: blocked.contains)
    }
}

final class AppSettings: ObservableObject {
    let url: URL
    @Published var value: Preferences {
        didSet {
            do { try JSONEncoder().encode(value).write(to: url, options: .atomic) } catch {
                NSLog("Settings save failed: %@", error.localizedDescription)
            }
        }
    }
    init(root: URL) {
        url = root.appendingPathComponent("settings.json")
        value = (try? JSONDecoder().decode(Preferences.self, from: Data(contentsOf: url))) ?? Preferences()
    }
}

extension String {
    var webURL: URL? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
            let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
            url.host != nil
        else { return nil }
        return url
    }
}
