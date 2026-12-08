import AVFoundation
import AVKit
import AppKit
import ImageIO
import PDFKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers

enum FilePreviewKind: Equatable {
    case missing
    case animatedImage(URL)
    case image(URL)
    case video(URL)
    case pdf(URL)
    case text(URL)
    case quickLook(URL)

    static func isImageFile(path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .image) && !type.conforms(to: .svg)
    }

    static func icon(forFile path: String) -> NSImage {
        if FileManager.default.fileExists(atPath: path) {
            return NSWorkspace.shared.icon(forFile: path)
        }
        let ext = URL(fileURLWithPath: path).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            return NSWorkspace.shared.icon(for: type)
        }
        return NSWorkspace.shared.icon(for: .data)
    }

    static func detect(url: URL) -> FilePreviewKind {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return .missing
        }
        if isDir.boolValue {
            return .quickLook(url)
        }
        let ext = url.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)

        if let type, type.conforms(to: .movie) || type.conforms(to: .video)
            || ["mp4", "mov", "m4v", "webm"].contains(ext)
        {
            return .video(url)
        }
        if let type, type.conforms(to: .pdf) || ext == "pdf" {
            return .pdf(url)
        }
        if let type, type.conforms(to: .svg) || ext == "svg" {
            return .quickLook(url)
        }
        if let type, type.conforms(to: .image) {
            if type.conforms(to: .gif) || ext == "gif" || isMultiFrameImage(url) {
                return .animatedImage(url)
            }
            return .image(url)
        }
        if isLikelyTextFile(url: url, ext: ext, type: type) {
            return .text(url)
        }
        return .quickLook(url)
    }

    private static func isMultiFrameImage(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(src) > 1
    }

    private static func isLikelyTextFile(url: URL, ext: String, type: UTType?) -> Bool {
        let quickLookPreferred: Set<String> = ["html", "htm", "rtf", "rtfd", "doc", "docx", "xls", "xlsx", "ppt", "pptx"]
        if quickLookPreferred.contains(ext) { return false }

        let knownTextExts: Set<String> = [
            "txt", "md", "markdown", "json", "jsonc", "jsonl", "yaml", "yml", "toml", "ini", "conf", "cfg", "env",
            "xml", "plist", "csv", "tsv", "log", "sql", "graphql", "proto", "thrift",
            "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts", "css", "scss", "less",
            "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "go", "rs", "py", "rb", "java", "kt", "kts",
            "sh", "zsh", "bash", "fish", "makefile", "dockerfile", "gitignore", "editorconfig",
        ]
        if knownTextExts.contains(ext) { return true }
        if let type,
            type.conforms(to: .sourceCode) || type.conforms(to: .plainText) || type.conforms(to: .json)
                || type.conforms(to: .yaml) || type.conforms(to: .xml) || type.conforms(to: .shellScript)
        {
            return true
        }
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
            info.isRegularFile == true,
            let size = info.fileSize, size > 0, size <= 256 * 1024,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        let sample = (try? handle.read(upToCount: 4096)) ?? Data()
        return !sample.isEmpty && !sample.contains(0) && String(data: sample, encoding: .utf8) != nil
    }
}

struct FilePreviewCanvas: View {
    let url: URL
    @State private var kind: FilePreviewKind?

    var body: some View {
        Group {
            switch kind {
            case .missing:
                ContentUnavailableView(
                    "文件不存在或已移动",
                    systemImage: "doc.questionmark",
                    description: Text(url.lastPathComponent)
                )
            case .animatedImage(let target):
                AnimatedImagePreview(url: target)
                    .padding(10)
            case .image(let target):
                StaticImageFilePreview(url: target)
            case .video(let target):
                SilentVideoPreview(url: target)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(10)
            case .pdf(let target):
                PDFFilePreview(url: target)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(8)
            case .text(let target):
                TextFilePreview(url: target)
            case .quickLook(let target):
                QuickLookFilePreview(url: target)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(8)
            case nil:
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .clipped()
        .task(id: url) {
            let detected = await Task.detached(priority: .userInitiated) {
                FilePreviewKind.detect(url: url)
            }.value
            if !Task.isCancelled {
                kind = detected
            }
        }
    }
}

final class FileRowVisualCache {
    static let shared = FileRowVisualCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 160
        return c
    }()

    func thumbnailIfImage(path: String) -> NSImage? {
        let key = ("thumb:" + path) as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard FilePreviewKind.isImageFile(path: path),
            FileManager.default.fileExists(atPath: path),
            let cg = DatabaseManager.scaled(URL(fileURLWithPath: path), limit: 96)
        else { return nil }
        let img = NSImage(cgImage: cg, size: .zero)
        cache.setObject(img, forKey: key)
        return img
    }

    func cachedThumbnail(path: String) -> NSImage? {
        cache.object(forKey: ("thumb:" + path) as NSString)
    }

    func icon(path: String) -> NSImage {
        let key = ("icon:" + path) as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let icon = FilePreviewKind.icon(forFile: path)
        cache.setObject(icon, forKey: key)
        return icon
    }

    func clear() {
        cache.removeAllObjects()
    }
}

private struct StaticImageFilePreview: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            let loaded = await Task.detached(priority: .userInitiated) { () -> NSImage? in
                if let cg = DatabaseManager.scaled(url, limit: 1600) {
                    return NSImage(cgImage: cg, size: .zero)
                }
                return NSImage(contentsOf: url)
            }.value
            if !Task.isCancelled {
                image = loaded
            }
        }
    }
}

private struct AnimatedImagePreview: NSViewRepresentable {
    let url: URL

    final class Container: NSView {
        let imageView = NSImageView()
        var currentURL: URL?

        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            setContentHuggingPriority(.defaultLow, for: .horizontal)
            setContentHuggingPriority(.defaultLow, for: .vertical)
            imageView.imageScaling = .scaleProportionallyDown
            imageView.imageAlignment = .alignCenter
            imageView.animates = true
            imageView.canDrawSubviewsIntoLayer = true
            imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
            imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
            imageView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(imageView)
            NSLayoutConstraint.activate([
                imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
                imageView.topAnchor.constraint(equalTo: topAnchor),
                imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        required init?(coder: NSCoder) { fatalError("unsupported") }
    }

    func makeNSView(context: Context) -> Container { Container(frame: .zero) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Container, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateNSView(_ view: Container, context: Context) {
        guard view.currentURL != url else { return }
        view.currentURL = url
        view.imageView.image = NSImage(contentsOf: url)
        view.imageView.animates = true
    }

    static func dismantleNSView(_ view: Container, coordinator: ()) {
        view.imageView.animates = false
        view.imageView.image = nil
        view.currentURL = nil
    }
}

private struct SilentVideoPreview: NSViewRepresentable {
    let url: URL

    final class Coordinator {
        var currentURL: URL?
        var player: AVPlayer?
        var endObserver: NSObjectProtocol?

        func load(_ url: URL, into view: AVPlayerView) {
            guard currentURL != url else { return }
            cleanup(view: view)
            currentURL = url
            let item = AVPlayerItem(url: url)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.actionAtItemEnd = .none
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak player] _ in
                player?.seek(to: .zero)
                player?.play()
            }
            self.player = player
            view.player = player
            player.play()
        }

        func cleanup(view: AVPlayerView?) {
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
                self.endObserver = nil
            }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            view?.player = nil
            currentURL = nil
        }

        deinit {
            cleanup(view: nil)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = false
        view.videoGravity = .resizeAspect
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        context.coordinator.load(url, into: view)
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AVPlayerView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        context.coordinator.load(url, into: view)
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        coordinator.cleanup(view: view)
    }
}

private struct PDFFilePreview: NSViewRepresentable {
    let url: URL

    final class Coordinator {
        var currentURL: URL?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.backgroundColor = .clear
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PDFView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateNSView(_ view: PDFView, context: Context) {
        guard context.coordinator.currentURL != url else { return }
        context.coordinator.currentURL = url
        view.document = PDFDocument(url: url)
    }

    static func dismantleNSView(_ view: PDFView, coordinator: Coordinator) {
        view.document = nil
        coordinator.currentURL = nil
    }
}

private struct TextFilePreview: View {
    let url: URL
    @State private var content: String?
    @State private var truncated = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if truncated {
                Text("文件较大，当前预览前 512 KB 内容")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
            }
            if let content {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: content)
                        .font(.system(size: 12.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            } else if failed {
                QuickLookFilePreview(url: url)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(8)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .clipped()
        .task(id: url) {
            let maxBytes = 512 * 1024
            let loaded = await Task.detached(priority: .userInitiated) { () -> (String, Bool)? in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                let data = (try? handle.read(upToCount: maxBytes + 1)) ?? Data()
                let isTruncated = data.count > maxBytes
                let slice = isTruncated ? data.prefix(maxBytes) : data[...]
                guard !slice.contains(0) else { return nil }
                if let utf8 = String(data: slice, encoding: .utf8) {
                    return (utf8, isTruncated)
                }
                if isTruncated {
                    // Trim up to 3 trailing bytes if slice split a multi-byte UTF-8 character.
                    for trim in 1...3 where slice.count > trim {
                        if let utf8 = String(data: slice.dropLast(trim), encoding: .utf8) {
                            return (utf8, true)
                        }
                    }
                }
                return nil
            }.value
            if !Task.isCancelled {
                if let loaded {
                    content = loaded.0
                    truncated = loaded.1
                    failed = false
                } else {
                    content = nil
                    truncated = false
                    failed = true
                }
            }
        }
    }
}

private struct QuickLookFilePreview: NSViewRepresentable {
    let url: URL

    final class Coordinator {
        var currentURL: URL?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = false
        view.shouldCloseWithWindow = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: QLPreviewView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        guard context.coordinator.currentURL != url else { return }
        context.coordinator.currentURL = url
        view.previewItem = url as NSURL
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: Coordinator) {
        view.previewItem = nil
        view.close()
        coordinator.currentURL = nil
    }
}
