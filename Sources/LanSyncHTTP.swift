import Foundation

struct LanSyncHTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
    let remoteIP: String
}

struct LanSyncMultipartPart {
    let data: Data
    let fileName: String?
    let contentType: String?
}

enum LanSyncHTTPFrameStatus {
    case incomplete
    case complete(LanSyncHTTPRequest)
    case payloadTooLarge
    case badRequest
}

enum LanSyncHTTPParser {
    private static let headerSeparator = Data("\r\n\r\n".utf8)
    private static let crlf = Data("\r\n".utf8)

    static func parseFrame(buffer: Data, maxBodyBytes: Int, remoteIP: String) -> LanSyncHTTPFrameStatus {
        guard let sep = buffer.range(of: headerSeparator) else {
            if buffer.count > 65536 { return .payloadTooLarge }
            return .incomplete
        }
        let headerText = String(decoding: buffer[..<sep.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let first = lines.first else { return .badRequest }
        let parts = first.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return .badRequest }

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
                if !k.isEmpty {
                    headers[k] = v
                }
            }
        }

        let bodySlice = buffer[sep.upperBound...]
        let isChunked = (headers["transfer-encoding"] ?? "")
            .lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .contains("chunked")

        if isChunked {
            switch decodeChunked(bodySlice, maxBodyBytes: maxBodyBytes) {
            case .incomplete:
                return .incomplete
            case .payloadTooLarge:
                return .payloadTooLarge
            case .badRequest:
                return .badRequest
            case .complete(let decoded):
                return .complete(
                    LanSyncHTTPRequest(
                        method: method,
                        path: path,
                        query: query,
                        headers: headers,
                        body: decoded,
                        remoteIP: remoteIP
                    )
                )
            }
        }

        let expectedBodyLength: Int
        if let rawLen = headers["content-length"] {
            guard let parsed = Int(rawLen), parsed >= 0 else { return .badRequest }
            if parsed > maxBodyBytes { return .payloadTooLarge }
            expectedBodyLength = parsed
        } else {
            expectedBodyLength = 0
        }

        if bodySlice.count < expectedBodyLength {
            return .incomplete
        }

        let bodyEnd = buffer.index(sep.upperBound, offsetBy: expectedBodyLength)
        let body = expectedBodyLength > 0 ? Data(buffer[sep.upperBound..<bodyEnd]) : Data()
        return .complete(
            LanSyncHTTPRequest(
                method: method,
                path: path,
                query: query,
                headers: headers,
                body: body,
                remoteIP: remoteIP
            )
        )
    }

    private enum ChunkDecodeResult {
        case incomplete
        case complete(Data)
        case payloadTooLarge
        case badRequest
    }

    private static func decodeChunked(_ slice: Data.SubSequence, maxBodyBytes: Int) -> ChunkDecodeResult {
        var result = Data()
        var cursor = slice.startIndex
        let end = slice.endIndex

        while true {
            guard let lineEnd = slice.range(of: crlf, in: cursor..<end) else {
                return .incomplete
            }
            let sizeLine = String(decoding: slice[cursor..<lineEnd.lowerBound], as: UTF8.self)
            let sizeToken = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !sizeToken.isEmpty, let chunkSize = Int(sizeToken, radix: 16), chunkSize >= 0 else {
                return .badRequest
            }
            cursor = lineEnd.upperBound

            if chunkSize == 0 {
                // Consume optional trailer headers up to terminating CRLF
                if cursor + 2 <= end && slice[cursor] == 0x0D && slice[cursor + 1] == 0x0A {
                    return .complete(result)
                }
                if slice.range(of: headerSeparator, in: cursor..<end) != nil {
                    return .complete(result)
                }
                return .incomplete
            }

            if result.count + chunkSize > maxBodyBytes {
                return .payloadTooLarge
            }

            let available = slice.distance(from: cursor, to: end)
            if available < chunkSize + 2 {
                return .incomplete
            }

            let dataEnd = slice.index(cursor, offsetBy: chunkSize)
            guard slice[dataEnd] == 0x0D && slice[slice.index(after: dataEnd)] == 0x0A else {
                return .badRequest
            }
            result.append(slice[cursor..<dataEnd])
            cursor = slice.index(dataEnd, offsetBy: 2)
        }
    }

    static func constantTimeEqual(_ expected: String, _ provided: String) -> Bool {
        guard !expected.isEmpty else { return false }
        let a = Array(expected.utf8)
        let b = Array(provided.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    static func buildManifestJSON(token: String?) -> Data {
        var startURL = "/"
        if let token, !token.isEmpty {
            var comps = URLComponents()
            comps.path = "/"
            comps.queryItems = [URLQueryItem(name: "token", value: token)]
            startURL = comps.string ?? "/"
        }
        let manifest: [String: Any] = [
            "name": "超级剪贴板",
            "short_name": "剪贴板",
            "start_url": startURL,
            "display": "standalone",
            "background_color": "#f5f6f8",
            "theme_color": "#1677ff",
            "icons": [
                [
                    "src": "/icon.png",
                    "sizes": "192x192",
                    "type": "image/png",
                ]
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: manifest)) ?? Data("{}".utf8)
    }

    static func extractMultipartPart(body: Data, contentType: String) -> LanSyncMultipartPart? {
        guard let bRange = contentType.range(of: "boundary=", options: .caseInsensitive) else { return nil }
        var boundary = String(contentType[bRange.upperBound...])
        if let semi = boundary.firstIndex(of: ";") { boundary = String(boundary[..<semi]) }
        boundary = boundary.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        guard !boundary.isEmpty else { return nil }
        let delim = Data("--\(boundary)".utf8)
        var cursor = body.startIndex
        var textFallback: LanSyncMultipartPart?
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
            guard let sep = body.range(of: headerSeparator, in: partStart..<partEndRaw) else { continue }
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
            let candidate = LanSyncMultipartPart(data: partData, fileName: fileName, contentType: partCT)
            if fileName != nil || (partCT?.lowercased().hasPrefix("image/") ?? false) || looksLikeImageData(partData) {
                return candidate
            }
            if textFallback == nil { textFallback = candidate }
        }
        return textFallback
    }

    static func decodeBase64Image(_ raw: String) -> Data? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comma = s.firstIndex(of: ","), s.hasPrefix("data:") {
            s = String(s[s.index(after: comma)...])
        }
        let cleaned = s.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        return Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters)
    }

    static func looksLikeImageData(_ data: Data) -> Bool {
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

    static func sanitizeFileName(_ name: String) -> String {
        let normalized = name.replacingOccurrences(of: "\\", with: "/")
        let lastSegment = normalized.split(separator: "/").last.map(String.init) ?? ""
        let base = lastSegment
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base == "." || base == ".." {
            return "file-\(Int(Date().timeIntervalSince1970))"
        }
        return base
    }

    static func mobileHTML(hostName: String) -> String {
        let escapedHost = hostName
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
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
