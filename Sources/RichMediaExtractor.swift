import AppKit
import AVFoundation
import CryptoKit
import Foundation

struct RichImageSource: Equatable, Hashable {
    let localPath: String?
    let inlineData: Data?
    let fileExtension: String
    let dedupKey: String

    func loadData() -> Data? {
        if let inlineData { return inlineData }
        if let localPath { return try? Data(contentsOf: URL(fileURLWithPath: localPath), options: .mappedIfSafe) }
        return nil
    }
}

struct RichVideoSource: Equatable, Hashable {
    let mediaKey: String
    let localPath: String?
    let coverPath: String?
    let fileName: String
    let expectedSize: Int64
    let durationMs: Int
    let dedupKey: String

    var formattedDuration: String {
        guard durationMs > 0 else { return "" }
        let totalSeconds = max(1, (durationMs + 500) / 1000)
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

enum RichBlock: Equatable {
    case text(String)
    case image(RichImageSource)
    case video(RichVideoSource)
}

enum RichMediaExtractor {
    private static let larkSwRegex = try! NSRegularExpression(
        pattern: #"<lark-sw\b[^>]*>[\s\S]*?</lark-sw>"#, options: [.caseInsensitive]
    )
    private static let scriptStyleRegex = try! NSRegularExpression(
        pattern: #"<(script|style)\b[^>]*>[\s\S]*?</\1>"#, options: [.caseInsensitive]
    )
    private static let mediaTagRegex = try! NSRegularExpression(
        pattern: #"<(?:img|video)\b[^>]*>"#, options: [.caseInsensitive]
    )
    private static let attrRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z0-9_:\-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#,
        options: []
    )
    private static let blockBreakRegex = try! NSRegularExpression(
        pattern: #"(?i)<br\s*/?>|</(?:div|p|li|figure|figcaption|h[1-6]|tr|blockquote|section|article)\s*>"#,
        options: []
    )
    private static let anyTagRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#, options: [])
    private static let multiNewlineRegex = try! NSRegularExpression(pattern: #"\n{3,}"#, options: [])
    private static let numericEntityRegex = try! NSRegularExpression(pattern: #"&#(x[0-9a-fA-F]+|[0-9]+);"#, options: [])

    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv"]
    private static let nativeHTMLRichBundles: Set<String> = [
        "com.electron.lark",
        "com.bytedance.feishu",
        "com.larksuite.lark",
        "com.electron.lark.helper",
    ]

    static func isVideoPath(_ path: String) -> Bool {
        videoExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    static func isNativeHTMLRichPasteTarget(bundleID: String?) -> Bool {
        guard let bundleID = bundleID?.lowercased(), !bundleID.isEmpty else { return false }
        if nativeHTMLRichBundles.contains(bundleID) { return true }
        return bundleID.hasPrefix("com.electron.lark.") || bundleID.hasPrefix("com.bytedance.feishu.")
            || bundleID.hasPrefix("com.larksuite.lark.")
    }

    static func defaultSDKStorageRoots() -> [URL] {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ["LarkShell", "Feishu", "Lark"].map {
            appSupport.appendingPathComponent($0, isDirectory: true).appendingPathComponent("sdk_storage", isDirectory: true)
        }
    }

    static func defaultVideoSearchDirs(sdkStorageRoots: [URL]? = nil) -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dirs: [URL] = [
            appSupport.appendingPathComponent("SuperClipboard/rich_videos", isDirectory: true),
            home.appendingPathComponent("Downloads", isDirectory: true),
            home.appendingPathComponent("Desktop", isDirectory: true),
            home.appendingPathComponent("Movies", isDirectory: true),
            appSupport.appendingPathComponent("LarkShell/screenshot", isDirectory: true),
            appSupport.appendingPathComponent("Feishu/screenshot", isDirectory: true),
            appSupport.appendingPathComponent("Lark/screenshot", isDirectory: true),
        ]
        for root in (sdkStorageRoots ?? defaultSDKStorageRoots()) {
            guard let accounts = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for account in accounts {
                dirs.append(account.appendingPathComponent("resources/medias", isDirectory: true))
                dirs.append(account.appendingPathComponent("resources/files", isDirectory: true))
            }
        }
        return dirs
    }

    static func extractImages(html: Data, sdkStorageRoots: [URL]? = nil) -> [RichImageSource] {
        extractBlocks(html: html, plainText: "", fallbackImagePaths: [], sdkStorageRoots: sdkStorageRoots).compactMap {
            if case .image(let img) = $0 { return img }
            return nil
        }
    }

    static func extractVideos(
        html: Data, sdkStorageRoots: [URL]? = nil, videoSearchDirs: [URL]? = nil
    ) -> [RichVideoSource] {
        extractBlocks(
            html: html, plainText: "", fallbackImagePaths: [],
            sdkStorageRoots: sdkStorageRoots, videoSearchDirs: videoSearchDirs
        ).compactMap {
            if case .video(let vid) = $0 { return vid }
            return nil
        }
    }

    static func extractBlocks(
        html: Data?,
        plainText: String,
        fallbackImagePaths: [String] = [],
        sdkStorageRoots: [URL]? = nil,
        videoSearchDirs: [URL]? = nil
    ) -> [RichBlock] {
        var seenFallback = Set<String>()
        let existingFallbacks = fallbackImagePaths.filter { path in
            let std = URL(fileURLWithPath: path).standardizedFileURL.path
            return seenFallback.insert(std).inserted && FileManager.default.fileExists(atPath: path)
        }
        let fallbackVideos = existingFallbacks.filter { isVideoPath($0) }
        let fallbackImages = existingFallbacks.filter { !isVideoPath($0) }

        guard let html, let raw = String(data: html, encoding: .utf8), !raw.isEmpty else {
            return fallbackBlocks(plainText: plainText, imagePaths: fallbackImages, videoPaths: fallbackVideos)
        }
        let cleaned = sanitizeHTML(raw)
        let ns = cleaned as NSString
        let matches = mediaTagRegex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else {
            return fallbackBlocks(plainText: plainText, imagePaths: fallbackImages, videoPaths: fallbackVideos)
        }

        let roots = sdkStorageRoots ?? defaultSDKStorageRoots()
        let vDirs = videoSearchDirs ?? defaultVideoSearchDirs(sdkStorageRoots: roots)
        var blocks: [RichBlock] = []
        var seenMedia = Set<String>()
        var seenLocalPaths = Set<String>()
        var cursor = 0
        var resolvedImageIndex = 0
        var resolvedVideoIndex = 0

        func appendText(_ slice: String) {
            let text = htmlFragmentToText(slice)
            guard !text.isEmpty else { return }
            if case .text(let prev) = blocks.last {
                blocks[blocks.count - 1] = .text(prev + "\n" + text)
            } else {
                blocks.append(.text(text))
            }
        }

        for match in matches {
            let range = match.range
            if range.location > cursor {
                appendText(ns.substring(with: NSRange(location: cursor, length: range.location - cursor)))
            }
            cursor = range.location + range.length

            let tag = ns.substring(with: range)
            let isVideoTag = tag.lowercased().hasPrefix("<video")
            let attrs = parseAttributes(in: tag)

            if isVideoTag {
                let video = resolveVideo(
                    attrs: attrs,
                    fallbackVideoPath: resolvedVideoIndex < fallbackVideos.count ? fallbackVideos[resolvedVideoIndex] : nil,
                    fallbackCoverPath: resolvedImageIndex < fallbackImages.count ? fallbackImages[resolvedImageIndex] : nil,
                    sdkStorageRoots: roots,
                    videoSearchDirs: vDirs
                )
                if let video, seenMedia.insert(video.dedupKey).inserted {
                    if let lp = video.localPath {
                        seenLocalPaths.insert(URL(fileURLWithPath: lp).standardizedFileURL.path)
                    }
                    if let cp = video.coverPath {
                        seenLocalPaths.insert(URL(fileURLWithPath: cp).standardizedFileURL.path)
                    }
                    blocks.append(.video(video))
                    if video.localPath != nil && resolvedVideoIndex < fallbackVideos.count {
                        resolvedVideoIndex += 1
                    }
                    if video.coverPath != nil && resolvedImageIndex < fallbackImages.count {
                        resolvedImageIndex += 1
                    }
                }
            } else {
                if let resolved = resolveImage(attrs: attrs, sdkStorageRoots: roots) {
                    if seenMedia.insert(resolved.dedupKey).inserted {
                        if resolvedImageIndex < fallbackImages.count {
                            let cachedPath = fallbackImages[resolvedImageIndex]
                            let ext = URL(fileURLWithPath: cachedPath).pathExtension.lowercased()
                            seenLocalPaths.insert(URL(fileURLWithPath: cachedPath).standardizedFileURL.path)
                            blocks.append(.image(RichImageSource(
                                localPath: cachedPath,
                                inlineData: nil,
                                fileExtension: ext.isEmpty ? resolved.fileExtension : ext,
                                dedupKey: "cached:\(cachedPath)"
                            )))
                        } else {
                            if let lp = resolved.localPath {
                                seenLocalPaths.insert(URL(fileURLWithPath: lp).standardizedFileURL.path)
                            }
                            blocks.append(.image(resolved))
                        }
                        resolvedImageIndex += 1
                    }
                } else if resolvedImageIndex < fallbackImages.count {
                    let cachedPath = fallbackImages[resolvedImageIndex]
                    let std = URL(fileURLWithPath: cachedPath).standardizedFileURL.path
                    let ext = URL(fileURLWithPath: cachedPath).pathExtension.lowercased()
                    if seenLocalPaths.insert(std).inserted && seenMedia.insert("cached:\(cachedPath)").inserted {
                        blocks.append(.image(RichImageSource(
                            localPath: cachedPath,
                            inlineData: nil,
                            fileExtension: ext.isEmpty ? "png" : ext,
                            dedupKey: "cached:\(cachedPath)"
                        )))
                    }
                    resolvedImageIndex += 1
                }
            }
        }

        if cursor < ns.length {
            appendText(ns.substring(from: cursor))
        }

        let hasAnyMedia = blocks.contains {
            switch $0 {
            case .image, .video: return true
            case .text: return false
            }
        }
        if !hasAnyMedia {
            return fallbackBlocks(plainText: plainText, imagePaths: fallbackImages, videoPaths: fallbackVideos)
        }

        if resolvedImageIndex < fallbackImages.count {
            for cachedPath in fallbackImages[resolvedImageIndex...] {
                let std = URL(fileURLWithPath: cachedPath).standardizedFileURL.path
                if seenLocalPaths.insert(std).inserted && seenMedia.insert("cached:\(cachedPath)").inserted {
                    let ext = URL(fileURLWithPath: cachedPath).pathExtension.lowercased()
                    blocks.append(.image(RichImageSource(
                        localPath: cachedPath,
                        inlineData: nil,
                        fileExtension: ext.isEmpty ? "png" : ext,
                        dedupKey: "cached:\(cachedPath)"
                    )))
                }
            }
        }
        if resolvedVideoIndex < fallbackVideos.count {
            for vidPath in fallbackVideos[resolvedVideoIndex...] {
                let std = URL(fileURLWithPath: vidPath).standardizedFileURL.path
                if seenLocalPaths.insert(std).inserted && seenMedia.insert("videofile:\(vidPath)").inserted {
                    let url = URL(fileURLWithPath: vidPath)
                    let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    blocks.append(.video(RichVideoSource(
                        mediaKey: "",
                        localPath: vidPath,
                        coverPath: nil,
                        fileName: url.lastPathComponent,
                        expectedSize: size,
                        durationMs: 0,
                        dedupKey: "videofile:\(vidPath)"
                    )))
                }
            }
        }

        let hasAnyText = blocks.contains {
            if case .text(let t) = $0 { return !t.isEmpty }
            return false
        }
        if !hasAnyText {
            let trimmedPlain = cleanPlainFallback(plainText)
            if !trimmedPlain.isEmpty {
                blocks.insert(.text(trimmedPlain), at: 0)
            }
        }
        return blocks
    }

    private static func fallbackBlocks(plainText: String, imagePaths: [String], videoPaths: [String]) -> [RichBlock] {
        guard !imagePaths.isEmpty || !videoPaths.isEmpty else { return [] }
        var blocks: [RichBlock] = []
        let trimmed = cleanPlainFallback(plainText)
        if !trimmed.isEmpty { blocks.append(.text(trimmed)) }
        for path in imagePaths {
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            blocks.append(.image(RichImageSource(
                localPath: path,
                inlineData: nil,
                fileExtension: ext.isEmpty ? "png" : ext,
                dedupKey: "cached:\(path)"
            )))
        }
        for path in videoPaths {
            let url = URL(fileURLWithPath: path)
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            blocks.append(.video(RichVideoSource(
                mediaKey: "",
                localPath: path,
                coverPath: nil,
                fileName: url.lastPathComponent,
                expectedSize: size,
                durationMs: 0,
                dedupKey: "videofile:\(path)"
            )))
        }
        return blocks
    }

    private static func cleanPlainFallback(_ plainText: String) -> String {
        let trimmed = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        let stripped = trimmed
            .replacingOccurrences(of: "[图片]", with: "")
            .replacingOccurrences(of: "[视频]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? "" : trimmed
    }

    static func sanitizeHTML(_ raw: String) -> String {
        var s = larkSwRegex.stringByReplacingMatches(
            in: raw, range: NSRange(location: 0, length: (raw as NSString).length), withTemplate: ""
        )
        s = scriptStyleRegex.stringByReplacingMatches(
            in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: ""
        )
        return s
    }

    static func parseAttributes(in tag: String) -> [String: String] {
        let ns = tag as NSString
        var attrs: [String: String] = [:]
        for match in attrRegex.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1)).lowercased()
            let rawValue: String
            if match.range(at: 2).location != NSNotFound {
                rawValue = ns.substring(with: match.range(at: 2))
            } else if match.range(at: 3).location != NSNotFound {
                rawValue = ns.substring(with: match.range(at: 3))
            } else if match.range(at: 4).location != NSNotFound {
                rawValue = ns.substring(with: match.range(at: 4))
            } else {
                continue
            }
            attrs[name] = decodeHTMLEntities(rawValue)
        }
        return attrs
    }

    static func resolveVideo(
        attrs: [String: String],
        fallbackVideoPath: String?,
        fallbackCoverPath: String?,
        sdkStorageRoots: [URL],
        videoSearchDirs: [URL]
    ) -> RichVideoSource? {
        let fm = FileManager.default
        let fileName = attrs["data-lark-video-name"] ?? ""
        let expectedSize = Int64(attrs["data-lark-video-size"] ?? "") ?? 0
        let durationMs = Int(attrs["data-lark-video-duration"] ?? attrs["data-duration"] ?? "") ?? 0
        let mediaKey = attrs["data-key"] ?? attrs["data-media-key"] ?? ""

        var localVideo: String? = nil
        if let fb = fallbackVideoPath, fm.fileExists(atPath: fb) {
            localVideo = fb
        } else if let origin = attrs["data-origin-file"], origin.hasPrefix("/"), fm.fileExists(atPath: origin) {
            localVideo = origin
        } else if let src = attrs["src"], src.lowercased().hasPrefix("file://"),
            let url = URL(string: src), url.isFileURL, fm.fileExists(atPath: url.path)
        {
            localVideo = url.path
        } else {
            localVideo = findLocalVideo(
                fileName: fileName, mediaKey: mediaKey, expectedSize: expectedSize, searchDirs: videoSearchDirs
            )
        }

        var coverPath: String? = nil
        if let fbCover = fallbackCoverPath, fm.fileExists(atPath: fbCover) {
            coverPath = fbCover
        } else {
            var coverKeys: [String] = []
            if let k = attrs["data-crypto-token"], !k.isEmpty { coverKeys.append(k) }
            if let k = attrs["data-media-crypto-token"], !k.isEmpty { coverKeys.append(k) }
            if !coverKeys.isEmpty {
                coverPath = findSDKCachedImage(keys: coverKeys, roots: sdkStorageRoots)
            }
        }

        guard localVideo != nil || coverPath != nil || !fileName.isEmpty || expectedSize > 0 || !mediaKey.isEmpty else {
            return nil
        }

        let displayName: String
        if !fileName.isEmpty {
            displayName = fileName
        } else if let localVideo {
            displayName = URL(fileURLWithPath: localVideo).lastPathComponent
        } else {
            displayName = "video.mp4"
        }
        let dedup = !mediaKey.isEmpty
            ? "video:\(mediaKey)"
            : (localVideo.map { "videofile:\($0)" } ?? "videoname:\(displayName):\(expectedSize)")
        return RichVideoSource(
            mediaKey: mediaKey,
            localPath: localVideo,
            coverPath: coverPath,
            fileName: displayName,
            expectedSize: expectedSize,
            durationMs: durationMs,
            dedupKey: dedup
        )
    }

    static func findLocalVideo(
        fileName: String, mediaKey: String = "", expectedSize: Int64, searchDirs: [URL]
    ) -> String? {
        let fm = FileManager.default
        let cleanName = URL(fileURLWithPath: fileName).lastPathComponent

        // 0. Cached auto-downloaded file by mediaKey (e.g. rich_videos/<mediaKey>.mp4)
        if !mediaKey.isEmpty {
            let safeKey = mediaKey.replacingOccurrences(of: "/", with: "_")
            for dir in searchDirs {
                for ext in ["mp4", "mov", "webm", "mkv"] {
                    let candidate = dir.appendingPathComponent("\(safeKey).\(ext)").path
                    if fm.fileExists(atPath: candidate) {
                        return candidate
                    }
                }
            }
        }

        // 1. Direct filename hit (fastest)
        if !cleanName.isEmpty {
            for dir in searchDirs {
                let candidate = dir.appendingPathComponent(cleanName).path
                if fm.fileExists(atPath: candidate) {
                    return candidate
                }
            }
        }

        // 2. Duplicate suffix filename or exact/near-exact byte-size match
        guard expectedSize > 0 || !cleanName.isEmpty else { return nil }
        let stem = cleanName.isEmpty ? "" : URL(fileURLWithPath: cleanName).deletingPathExtension().lastPathComponent
        let now = Date()
        var bestNearMatch: (path: String, diff: Int64)?

        for dir in searchDirs {
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            let isScreenshotDir = dir.lastPathComponent.lowercased() == "screenshot"
            for url in urls {
                let ext = url.pathExtension.lowercased()
                guard videoExtensions.contains(ext) else { continue }
                guard let vals = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
                ), vals.isRegularFile == true, let sz = vals.fileSize else { continue }
                let fileSize = Int64(sz)

                if expectedSize > 0 && fileSize == expectedSize {
                    return url.path
                }
                if !stem.isEmpty {
                    let name = url.lastPathComponent
                    if name.hasPrefix(stem + " (") || name.hasPrefix(stem + "-") {
                        if expectedSize == 0 || abs(fileSize - expectedSize) <= max(16_384, expectedSize / 50) {
                            return url.path
                        }
                    }
                }
                // Local screen-recorder source before slight remuxing on upload (< 2% diff, recent 24h)
                if isScreenshotDir && expectedSize > 0 {
                    let diff = abs(fileSize - expectedSize)
                    let tolerance = max(16_384, expectedSize / 50)
                    let mtime = vals.contentModificationDate ?? .distantPast
                    if diff <= tolerance && now.timeIntervalSince(mtime) <= 86400 {
                        if bestNearMatch == nil || diff < bestNearMatch!.diff {
                            bestNearMatch = (url.path, diff)
                        }
                    }
                }
            }
        }
        return bestNearMatch?.path
    }

    static func extractVideoKeyframes(from videoURL: URL, count: Int = 4, maxDimension: CGFloat = 1440) async -> [Data] {
        let asset = AVURLAsset(url: videoURL)
        guard let duration = try? await asset.load(.duration) else { return [] }
        let durationSeconds = CMTimeGetSeconds(duration)
        guard durationSeconds.isFinite && durationSeconds > 0 else { return [] }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.4, preferredTimescale: 600)

        let targetCount = max(1, min(8, count))
        let fractions: [Double]
        if targetCount == 1 {
            fractions = [0.5]
        } else {
            fractions = (0..<targetCount).map { i in
                0.08 + (0.84 * Double(i) / Double(targetCount - 1))
            }
        }

        var frames: [Data] = []
        for frac in fractions {
            let t = CMTime(seconds: durationSeconds * frac, preferredTimescale: 600)
            if let (cg, _) = try? await generator.image(at: t),
                let png = try? QRCodeHelper.png(cg)
            {
                frames.append(png)
            }
        }
        return frames
    }

    static func resolveImage(attrs: [String: String], sdkStorageRoots: [URL]) -> RichImageSource? {
        let fm = FileManager.default
        let cls = (attrs["class"] ?? "").lowercased()
        if cls.contains("emoji") || cls.contains("avatar") {
            return nil
        }

        // 1. Direct local origin file (e.g., Feishu/Lark rich message data-origin-file)
        if let origin = attrs["data-origin-file"], !origin.isEmpty, origin.hasPrefix("/"),
            fm.fileExists(atPath: origin)
        {
            return makeFileSource(origin)
        }

        // 2. Local path embedded in src (native-resource://sdk/image?...&path=... or file://...)
        if let src = attrs["src"], !src.isEmpty {
            if src.lowercased().hasPrefix("data:image/") {
                if let inline = decodeDataURI(src) {
                    return inline
                }
            }
            if src.lowercased().hasPrefix("file://"), let url = URL(string: src), url.isFileURL,
                fm.fileExists(atPath: url.path)
            {
                return makeFileSource(url.path)
            }
            if src.lowercased().hasPrefix("native-resource://") {
                let query = parseQueryItems(from: src)
                if let path = query["path"], path.hasPrefix("/"), fm.fileExists(atPath: path) {
                    return makeFileSource(path)
                }
            }
        }

        // 3. Direct local path in data-image-key (e.g. newly sent local image)
        if let keyAttr = attrs["data-image-key"], keyAttr.hasPrefix("/"), fm.fileExists(atPath: keyAttr) {
            return makeFileSource(keyAttr)
        }

        // 4. Lark/Feishu SDK image cache lookup by image key (imkey://... / src?key=... / data-image-key)
        var candidateKeys: [String] = []
        if let uri = attrs["data-lark-image-uri"], !uri.isEmpty {
            if let k = extractImKey(from: uri) { candidateKeys.append(k) }
        }
        if let src = attrs["src"], src.lowercased().hasPrefix("native-resource://") {
            let query = parseQueryItems(from: src)
            if let k = query["key"], !k.isEmpty { candidateKeys.append(k) }
        }
        if let keyAttr = attrs["data-image-key"], !keyAttr.isEmpty, !keyAttr.hasPrefix("/") {
            candidateKeys.append(keyAttr)
        }

        if !candidateKeys.isEmpty, let path = findSDKCachedImage(keys: candidateKeys, roots: sdkStorageRoots) {
            return makeFileSource(path)
        }

        return nil
    }

    private static func makeFileSource(_ path: String) -> RichImageSource {
        let ext = normalizedImageExtension(URL(fileURLWithPath: path).pathExtension)
        return RichImageSource(localPath: path, inlineData: nil, fileExtension: ext, dedupKey: "file:\(path)")
    }

    private static func normalizedImageExtension(_ raw: String) -> String {
        let lower = raw.lowercased()
        switch lower {
        case "jpg", "jpeg": return "jpg"
        case "png", "gif", "webp", "heic", "tiff", "bmp": return lower
        default: return "png"
        }
    }

    private static func decodeDataURI(_ src: String) -> RichImageSource? {
        guard let comma = src.firstIndex(of: ",") else { return nil }
        let header = src[..<comma].lowercased()
        guard header.hasPrefix("data:image/"), header.contains(";base64") else { return nil }
        let subtypeStart = header.index(header.startIndex, offsetBy: "data:image/".count)
        let subtypeEnd = header.firstIndex(of: ";") ?? header.endIndex
        let subtype = String(header[subtypeStart..<subtypeEnd])
        let payloadStr = String(src[src.index(after: comma)...])
        guard let data = Data(base64Encoded: payloadStr, options: .ignoreUnknownCharacters),
            data.count >= 64
        else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let ext = normalizedImageExtension(subtype == "svg+xml" ? "png" : subtype)
        return RichImageSource(localPath: nil, inlineData: data, fileExtension: ext, dedupKey: "data:\(digest)")
    }

    private static func parseQueryItems(from urlString: String) -> [String: String] {
        guard let qIndex = urlString.firstIndex(of: "?") else { return [:] }
        let queryPart = urlString[urlString.index(after: qIndex)...]
        var result: [String: String] = [:]
        for pair in queryPart.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard !parts.isEmpty else { continue }
            let rawK = String(parts[0]).replacingOccurrences(of: "+", with: " ")
            let rawV = parts.count > 1 ? String(parts[1]).replacingOccurrences(of: "+", with: " ") : ""
            let k = rawK.removingPercentEncoding ?? rawK
            let v = rawV.removingPercentEncoding ?? rawV
            result[k] = v
        }
        return result
    }

    private static func extractImKey(from uri: String) -> String? {
        var s = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("imkey://") {
            s = String(s.dropFirst("imkey://".count))
        }
        if let q = s.firstIndex(of: "?") {
            s = String(s[..<q])
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return s.isEmpty ? nil : s
    }

    private static func stripVariantSuffix(_ key: String) -> String {
        for suffix in ["_MIDDLE_WEBP", "_THUMB_WEBP", "_MIDDLE", "_THUMB", "_ORIGIN"] {
            if key.hasSuffix(suffix) {
                return String(key.dropLast(suffix.count))
            }
        }
        return key
    }

    private static func findSDKCachedImage(keys: [String], roots: [URL]) -> String? {
        let fm = FileManager.default
        var imageDirs: [URL] = []
        for root in roots {
            guard let accounts = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for account in accounts {
                let dir = account.appendingPathComponent("resources/images", isDirectory: true)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
                    imageDirs.append(dir)
                }
            }
        }
        guard !imageDirs.isEmpty else { return nil }

        var orderedKeys: [String] = []
        var seen = Set<String>()
        for k in keys {
            let base = stripVariantSuffix(k)
            if !base.isEmpty, seen.insert(base).inserted { orderedKeys.append(base) }
        }
        for k in keys where !k.isEmpty {
            if seen.insert(k).inserted { orderedKeys.append(k) }
        }

        let preferredExts = ["png", "jpg", "jpeg", "gif", "webp", "heic", ""]
        for key in orderedKeys {
            for dir in imageDirs {
                for ext in preferredExts {
                    let filename = ext.isEmpty ? key : "\(key).\(ext)"
                    let path = dir.appendingPathComponent(filename).path
                    if fm.fileExists(atPath: path) {
                        return path
                    }
                }
            }
        }

        guard let primaryBase = orderedKeys.first else { return nil }
        var bestFallback: String?
        for dir in imageDirs {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in entries where name.hasPrefix(primaryBase) {
                let path = dir.appendingPathComponent(name).path
                if !name.contains("THUMB") {
                    return path
                }
                if bestFallback == nil { bestFallback = path }
            }
        }
        return bestFallback
    }

    static func htmlFragmentToText(_ fragment: String) -> String {
        var s = blockBreakRegex.stringByReplacingMatches(
            in: fragment, range: NSRange(location: 0, length: (fragment as NSString).length), withTemplate: "\n"
        )
        s = anyTagRegex.stringByReplacingMatches(
            in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: ""
        )
        s = decodeHTMLEntities(s)
        s = s.replacingOccurrences(of: "\u{00A0}", with: " ")
        s = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        s = multiNewlineRegex.stringByReplacingMatches(
            in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "\n\n"
        )
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var s = input
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        let ns = s as NSString
        let matches = numericEntityRegex.matches(in: s, range: NSRange(location: 0, length: ns.length))
        if !matches.isEmpty {
            let mutable = NSMutableString(string: s)
            for match in matches.reversed() {
                let token = ns.substring(with: match.range(at: 1))
                let code: UInt32?
                if token.lowercased().hasPrefix("x") {
                    code = UInt32(token.dropFirst(), radix: 16)
                } else {
                    code = UInt32(token, radix: 10)
                }
                if let code, let scalar = UnicodeScalar(code) {
                    mutable.replaceCharacters(in: match.range, with: String(scalar))
                }
            }
            s = mutable as String
        }
        return s.replacingOccurrences(of: "&amp;", with: "&")
    }
}
