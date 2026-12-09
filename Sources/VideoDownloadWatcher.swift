import Darwin
import Foundation

final class RichVideoDownloader {
    static let maxAutoDownloadBytes: Int64 = 150 * 1024 * 1024

    static let repoURL = URL(string: "https://github.com/ray204/lark-twin")!

    enum EnvironmentStatus: Equatable {
        case ready(regionLabel: String, hasCLI: Bool)
        case notLoggedIn(cliPath: String)
        case notInstalled

        var isReady: Bool {
            if case .ready = self { return true }
            return false
        }

        var shortLabel: String {
            switch self {
            case .ready(let region, _): return "已就绪（\(region)）"
            case .notLoggedIn: return "未登录（需执行 larkx auth qr）"
            case .notInstalled: return "未安装 lark-twin (larkx)"
            }
        }
    }

    private struct LarkCredentials: Decodable {
        let region: String?
        let cookies: [String: String]
    }

    private static var credentialsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".larkx/credentials.json")
    }

    static func locateCLI(searchPaths: [URL]? = nil) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = searchPaths ?? [
            home.appendingPathComponent(".local/bin/larkx"),
            URL(fileURLWithPath: "/opt/homebrew/bin/larkx"),
            URL(fileURLWithPath: "/usr/local/bin/larkx"),
        ]
        for url in candidates where fm.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }

    private static func loadDirectCredentials(from url: URL? = nil) -> (domain: String, regionLabel: String, cookieHeader: String)? {
        let targetURL = url ?? credentialsURL
        guard let data = try? Data(contentsOf: targetURL),
            let creds = try? JSONDecoder().decode(LarkCredentials.self, from: data),
            let session = creds.cookies["session"], !session.isEmpty
        else { return nil }
        let region = (creds.region ?? "feishu").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isLark = region == "lark"
        let domain = isLark ? "larksuite.com" : "feishu.cn"
        let label = isLark ? "Lark" : "飞书"
        let header = creds.cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        return (domain, label, header)
    }

    static func checkEnvironment(
        credentialsFile: URL? = nil,
        cliSearchPaths: [URL]? = nil
    ) -> EnvironmentStatus {
        let cli = locateCLI(searchPaths: cliSearchPaths)
        if let creds = loadDirectCredentials(from: credentialsFile) {
            return .ready(regionLabel: creds.regionLabel, hasCLI: cli != nil)
        }
        if let cli {
            return .notLoggedIn(cliPath: cli.path)
        }
        return .notInstalled
    }

    static var isAvailable: Bool {
        checkEnvironment().isReady
    }

    private let lock = NSLock()
    private var inFlightKeys = Set<String>()
    private var activeProcesses: [String: Process] = [:]
    private var activeSessions: [String: URLSession] = [:]

    deinit {
        cancelAll()
    }

    func cancelAll() {
        lock.lock()
        let procs = Array(activeProcesses.values)
        let sessions = Array(activeSessions.values)
        activeProcesses.removeAll()
        activeSessions.removeAll()
        inFlightKeys.removeAll()
        lock.unlock()
        for p in procs where p.isRunning { p.terminate() }
        for s in sessions { s.invalidateAndCancel() }
    }

    func download(
        video: RichVideoSource,
        into directory: URL,
        allowLarge: Bool = false,
        progress: ((Int64, Int64, TimeInterval) -> Void)? = nil,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard !video.mediaKey.isEmpty else {
            completion(.failure(ClipError("缺少视频资源标识")))
            return
        }
        guard Self.isAvailable else {
            completion(.failure(ClipError("本机未检测到 larkx 工具或凭证")))
            return
        }
        if !allowLarge && video.expectedSize > Self.maxAutoDownloadBytes {
            completion(.failure(ClipError("视频超过 150 MB，请手动下载或点击预览区「拉取视频」")))
            return
        }

        let safeKey = video.mediaKey.replacingOccurrences(of: "/", with: "_")
        let ext = {
            let e = URL(fileURLWithPath: video.fileName).pathExtension.lowercased()
            return ["mp4", "mov", "webm", "mkv"].contains(e) ? e : "mp4"
        }()
        let dest = directory.appendingPathComponent("\(safeKey).\(ext)")
        if FileManager.default.fileExists(atPath: dest.path) {
            completion(.success(dest.path))
            return
        }

        lock.lock()
        if inFlightKeys.contains(safeKey) {
            lock.unlock()
            return
        }
        inFlightKeys.insert(safeKey)
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let partURL = directory.appendingPathComponent("\(safeKey).\(ext).part-\(UUID().uuidString.prefix(8))")
            let startedAt = Date()
            defer {
                try? FileManager.default.removeItem(at: partURL)
                self.lock.lock()
                self.inFlightKeys.remove(safeKey)
                self.activeProcesses.removeValue(forKey: safeKey)
                self.activeSessions.removeValue(forKey: safeKey)
                self.lock.unlock()
            }

            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }

            // Fast path: native Swift URLSession parallel Range download (zero Python cold start).
            if let creds = Self.loadDirectCredentials() {
                let fastOK = self.downloadDirectNative(
                    safeKey: safeKey,
                    mediaKey: video.mediaKey,
                    expectedSize: video.expectedSize,
                    domain: creds.domain,
                    cookieHeader: creds.cookieHeader,
                    partURL: partURL,
                    startedAt: startedAt,
                    progress: progress
                )
                if fastOK {
                    do {
                        if FileManager.default.fileExists(atPath: dest.path) {
                            try? FileManager.default.removeItem(at: dest)
                        }
                        try FileManager.default.moveItem(at: partURL, to: dest)
                        DispatchQueue.main.async { completion(.success(dest.path)) }
                        return
                    } catch {
                        // Fall through to CLI fallback on move error
                        try? FileManager.default.removeItem(at: partURL)
                    }
                } else {
                    try? FileManager.default.removeItem(at: partURL)
                }
            }

            // Fallback path: larkx CLI (also handles automatic credential refresh when cookies expire).
            guard let cli = Self.locateCLI() else {
                DispatchQueue.main.async {
                    completion(.failure(ClipError("自动拉取视频失败，可在飞书手动点击下载")))
                }
                return
            }
            self.downloadViaCLI(
                cli: cli,
                safeKey: safeKey,
                video: video,
                partURL: partURL,
                dest: dest,
                startedAt: startedAt,
                progress: progress,
                completion: completion
            )
        }
    }

    private func downloadDirectNative(
        safeKey: String,
        mediaKey: String,
        expectedSize: Int64,
        domain: String,
        cookieHeader: String,
        partURL: URL,
        startedAt: Date,
        progress: ((Int64, Int64, TimeInterval) -> Void)?
    ) -> Bool {
        guard let encodedKey = mediaKey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
            let url = URL(string: "https://internal-api-lark-file.\(domain)/download/messages/0/keys/\(encodedKey)?chat_id=0")
        else { return false }

        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 90
        config.requestCachePolicy = .reloadIgnoringLocalCacheData

        let totalSize: Int64
        if expectedSize > 0 {
            totalSize = expectedSize
        } else {
            // Probe exact size via a tiny 1-byte Range request when expectedSize wasn't in HTML.
            let probeSession = URLSession(configuration: config)
            defer { probeSession.finishTasksAndInvalidate() }
            let probeSem = DispatchSemaphore(value: 0)
            var probed: Int64 = 0
            var probeReq = URLRequest(url: url)
            probeReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            probeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            probeSession.dataTask(with: probeReq) { _, resp, _ in
                if let http = resp as? HTTPURLResponse, http.statusCode == 206,
                    let cr = http.value(forHTTPHeaderField: "Content-Range"),
                    let slash = cr.lastIndex(of: "/"),
                    let parsed = Int64(cr[cr.index(after: slash)...])
                {
                    probed = parsed
                }
                probeSem.signal()
            }.resume()
            _ = probeSem.wait(timeout: .now() + 12)
            guard probed > 1024 else { return false }
            totalSize = probed
        }

        let partCount: Int
        if totalSize >= 12 * 1024 * 1024 {
            partCount = 6
        } else if totalSize >= 1_500_000 {
            partCount = 4
        } else {
            partCount = 1
        }

        let fd = open(partURL.path, O_CREAT | O_RDWR | O_TRUNC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard ftruncate(fd, off_t(totalSize)) == 0 else { return false }

        final class ParallelDelegate: NSObject, URLSessionDataDelegate {
            let fd: Int32
            let totalSize: Int64
            let startedAt: Date
            let progress: ((Int64, Int64, TimeInterval) -> Void)?
            let stateLock = NSLock()
            var taskOffsets: [Int: Int64] = [:]
            var taskEnds: [Int: Int64] = [:]
            var taskExpectedCode: [Int: Int] = [:]
            var receivedTotal: Int64 = 0
            var lastProgressTime: Date = .distantPast
            var failed = false
            let group = DispatchGroup()

            init(fd: Int32, totalSize: Int64, startedAt: Date, progress: ((Int64, Int64, TimeInterval) -> Void)?) {
                self.fd = fd
                self.totalSize = totalSize
                self.startedAt = startedAt
                self.progress = progress
            }

            func register(task: URLSessionDataTask, start: Int64, end: Int64, expectedCode: Int) {
                stateLock.lock()
                taskOffsets[task.taskIdentifier] = start
                taskEnds[task.taskIdentifier] = end
                taskExpectedCode[task.taskIdentifier] = expectedCode
                stateLock.unlock()
                group.enter()
            }

            func urlSession(
                _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
            ) {
                guard let http = response as? HTTPURLResponse else {
                    markFailed(session)
                    completionHandler(.cancel)
                    return
                }
                stateLock.lock()
                let expected = taskExpectedCode[dataTask.taskIdentifier] ?? 206
                stateLock.unlock()
                if http.statusCode != expected && !(expected == 200 && http.statusCode == 206) {
                    markFailed(session)
                    completionHandler(.cancel)
                    return
                }
                completionHandler(.allow)
            }

            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                guard !data.isEmpty else { return }
                stateLock.lock()
                if failed {
                    stateLock.unlock()
                    return
                }
                let id = dataTask.taskIdentifier
                let offset = taskOffsets[id] ?? 0
                let end = taskEnds[id] ?? (totalSize - 1)
                let nextOffset = offset + Int64(data.count)
                if nextOffset > end + 1 {
                    failed = true
                    stateLock.unlock()
                    session.invalidateAndCancel()
                    return
                }
                taskOffsets[id] = nextOffset
                receivedTotal += Int64(data.count)
                let currentTotal = receivedTotal
                let now = Date()
                let shouldEmit = progress != nil && now.timeIntervalSince(lastProgressTime) >= 0.08
                if shouldEmit { lastProgressTime = now }
                stateLock.unlock()

                let wrote = data.withUnsafeBytes { rawBuf -> Bool in
                    guard let base = rawBuf.baseAddress else { return false }
                    var written = 0
                    while written < data.count {
                        let n = pwrite(fd, base.advanced(by: written), data.count - written, off_t(offset) + off_t(written))
                        if n <= 0 { return false }
                        written += n
                    }
                    return true
                }
                if !wrote {
                    markFailed(session)
                    return
                }
                if shouldEmit, let progress {
                    let elapsed = now.timeIntervalSince(startedAt)
                    DispatchQueue.main.async { progress(currentTotal, self.totalSize, elapsed) }
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                if error != nil {
                    markFailed(session)
                }
                group.leave()
            }

            private func markFailed(_ session: URLSession) {
                stateLock.lock()
                let already = failed
                failed = true
                stateLock.unlock()
                if !already {
                    session.invalidateAndCancel()
                }
            }
        }

        let delegate = ParallelDelegate(fd: fd, totalSize: totalSize, startedAt: startedAt, progress: progress)
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 6
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: delegateQueue)
        lock.lock()
        activeSessions[safeKey] = session
        lock.unlock()

        let chunkSize = (totalSize + Int64(partCount) - 1) / Int64(partCount)
        for i in 0..<partCount {
            let start = Int64(i) * chunkSize
            let end = min(totalSize - 1, start + chunkSize - 1)
            guard start <= end else { continue }
            var req = URLRequest(url: url)
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            let expectedCode: Int
            if partCount > 1 {
                req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                expectedCode = 206
            } else {
                expectedCode = 200
            }
            let task = session.dataTask(with: req)
            delegate.register(task: task, start: start, end: end, expectedCode: expectedCode)
            task.resume()
        }

        let waitResult = delegate.group.wait(timeout: .now() + 90)
        session.finishTasksAndInvalidate()

        delegate.stateLock.lock()
        let ok = (waitResult == .success) && !delegate.failed && delegate.receivedTotal == totalSize
        delegate.stateLock.unlock()
        if ok, let progress {
            let elapsed = Date().timeIntervalSince(startedAt)
            DispatchQueue.main.async { progress(totalSize, totalSize, elapsed) }
        }
        return ok
    }

    private func downloadViaCLI(
        cli: URL,
        safeKey: String,
        video: RichVideoSource,
        partURL: URL,
        dest: URL,
        startedAt: Date,
        progress: ((Int64, Int64, TimeInterval) -> Void)?,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let proc = Process()
        let errPipe = Pipe()
        proc.executableURL = cli
        proc.arguments = ["download", "--key", video.mediaKey, "--chat", "0", "-o", partURL.path]
        proc.standardOutput = Pipe()
        proc.standardError = errPipe
        var env = ProcessInfo.processInfo.environment
        let extraPath = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ].joined(separator: ":")
        env["PATH"] = extraPath + ":" + (env["PATH"] ?? "")
        proc.environment = env

        do {
            lock.lock()
            activeProcesses[safeKey] = proc
            lock.unlock()

            try proc.run()
            let timeoutWork = DispatchWorkItem { [weak proc] in
                if let proc, proc.isRunning { proc.terminate() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 90, execute: timeoutWork)

            var progressTimer: DispatchSourceTimer?
            if let progress {
                let partPath = partURL.path
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now(), repeating: .milliseconds(200))
                timer.setEventHandler {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: partPath)
                    let currentBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    let elapsed = Date().timeIntervalSince(startedAt)
                    DispatchQueue.main.async {
                        progress(currentBytes, video.expectedSize, elapsed)
                    }
                }
                timer.resume()
                progressTimer = timer
            }

            proc.waitUntilExit()
            progressTimer?.cancel()
            timeoutWork.cancel()

            let finalAttrs = try? FileManager.default.attributesOfItem(atPath: partURL.path)
            let finalSize = (finalAttrs?[.size] as? NSNumber)?.int64Value ?? 0
            guard proc.terminationStatus == 0,
                FileManager.default.fileExists(atPath: partURL.path),
                finalSize > 1024
            else {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errMsg = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                NSLog(
                    "RichVideoDownloader CLI fallback failed (exit=%d, size=%lld): %@",
                    proc.terminationStatus, finalSize, errMsg
                )
                let msg = errMsg.isEmpty ? "自动拉取视频失败，可在飞书手动点击下载" : "视频拉取失败：\(errMsg.prefix(80))"
                DispatchQueue.main.async { completion(.failure(ClipError(msg))) }
                return
            }

            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: partURL, to: dest)
            DispatchQueue.main.async { completion(.success(dest.path)) }
        } catch {
            DispatchQueue.main.async { completion(.failure(error)) }
        }
    }
}

final class VideoDownloadWatcher {
    private struct PendingWatch {
        let itemHash: String
        let expectedVideos: [RichVideoSource]
        let startedAt: Date
        let expiresAt: Date
        let baselineFiles: Set<String>
        var stableSizes: [String: Int64]
    }

    private let watchDirs: [URL]
    private var timer: Timer?
    private var pending: PendingWatch?
    private let onMatched: (String, String, RichVideoSource) -> Void

    init(watchDirs: [URL]? = nil, onMatched: @escaping (String, String, RichVideoSource) -> Void) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.watchDirs = watchDirs ?? [
            home.appendingPathComponent("Downloads", isDirectory: true),
            home.appendingPathComponent("Desktop", isDirectory: true),
        ]
        self.onMatched = onMatched
    }

    deinit {
        stop()
    }

    func watch(itemHash: String, unresolvedVideos: [RichVideoSource], timeout: TimeInterval = 90) {
        guard !unresolvedVideos.isEmpty else { return }
        DispatchQueue.main.async {
            self.stop()
            let baseline = self.snapshotExistingFiles()
            let now = Date()
            self.pending = PendingWatch(
                itemHash: itemHash,
                expectedVideos: unresolvedVideos,
                startedAt: now,
                expiresAt: now.addingTimeInterval(timeout),
                baselineFiles: baseline,
                stableSizes: [:]
            )
            let t = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in self?.poll() }
            t.tolerance = 0.15
            RunLoop.main.add(t, forMode: .common)
            self.timer = t
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pending = nil
    }

    private func snapshotExistingFiles() -> Set<String> {
        let fm = FileManager.default
        var set = Set<String>()
        for dir in watchDirs {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names {
                set.insert(dir.appendingPathComponent(name).path)
            }
        }
        return set
    }

    private func poll() {
        guard var current = pending else {
            stop()
            return
        }
        let now = Date()
        if now >= current.expiresAt {
            stop()
            return
        }

        let fm = FileManager.default
        var matchedPath: String?
        var matchedSpec: RichVideoSource?

        for dir in watchDirs {
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in urls {
                guard RichMediaExtractor.isVideoPath(url.path) else { continue }
                guard let vals = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
                ), vals.isRegularFile == true, let rawSize = vals.fileSize, rawSize > 10_000 else { continue }
                let size = Int64(rawSize)
                let path = url.path
                let name = url.lastPathComponent
                let mtime = vals.contentModificationDate ?? .distantPast
                let isNew = !current.baselineFiles.contains(path) || mtime >= current.startedAt.addingTimeInterval(-2)

                for spec in current.expectedVideos {
                    let cleanExpected = URL(fileURLWithPath: spec.fileName).lastPathComponent
                    let exactName = !cleanExpected.isEmpty && name == cleanExpected
                    let exactSize = spec.expectedSize > 0 && size == spec.expectedSize
                    if exactSize || (exactName && (spec.expectedSize == 0 || size == spec.expectedSize)) {
                        matchedPath = path
                        matchedSpec = spec
                        break
                    }
                    if isNew {
                        if let prev = current.stableSizes[path], prev == size {
                            let nearSize = spec.expectedSize == 0
                                || abs(size - spec.expectedSize) <= max(65_536, spec.expectedSize / 20)
                            if nearSize || current.expectedVideos.count == 1 {
                                matchedPath = path
                                matchedSpec = spec
                                break
                            }
                        } else {
                            current.stableSizes[path] = size
                        }
                    }
                }
                if matchedPath != nil { break }
            }
            if matchedPath != nil { break }
        }

        if let matchedPath, let matchedSpec {
            let hash = current.itemHash
            stop()
            onMatched(hash, matchedPath, matchedSpec)
        } else {
            pending = current
        }
    }
}
