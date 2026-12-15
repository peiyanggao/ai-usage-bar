import AppKit
import Foundation
import Security

// MARK: - Config

enum Config {
    static let keychainService = "Claude Code-credentials"
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let tokenURL = URL(string: "https://console.anthropic.com/v1/oauth/token")!
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let oauthBeta = "oauth-2025-04-20"
    static let refreshSkew: TimeInterval = 120
    static let pollInterval: TimeInterval = 180
}

// MARK: - Keychain (shared with Claude Code)

enum Keychain {
    static func read() -> [String: Any]? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Config.keychainService,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any]
        else { return nil }
        return oauth
    }

    static func write(oauth: [String: Any]) {
        let wrapped = ["claudeAiOauth": oauth]
        guard let data = try? JSONSerialization.data(withJSONObject: wrapped) else { return }
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Config.keychainService,
        ]
        let status = SecItemUpdate(match as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = match
            add[kSecValueData as String] = data
            add[kSecAttrAccount as String] = NSUserName()
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

// MARK: - Token management

final class TokenManager {
    private(set) var accessToken: String?
    private var expiresAt: Date = .distantPast
    private var refreshCooldownUntil: Date = .distantPast

    enum TokenError: LocalizedError {
        case noCredentials, refreshFailed(String), rateLimited
        var errorDescription: String? {
            switch self {
            case .noCredentials: return "Sign in to Claude Code or select Claude in the Chrome extension."
            case .refreshFailed(let m): return "Token refresh failed · \(m)"
            case .rateLimited: return "Refresh rate limited. Try again later."
            }
        }
    }

    var isFresh: Bool {
        accessToken != nil && Date() < expiresAt.addingTimeInterval(-Config.refreshSkew)
    }

    func loadFromKeychain() {
        accessToken = nil
        expiresAt = .distantPast
        guard let oauth = Keychain.read() else { return }
        if let tok = oauth["accessToken"] as? String { accessToken = tok }
        if let exp = oauth["expiresAt"] as? Double {
            expiresAt = Date(timeIntervalSince1970: exp / 1000.0)
        }
    }

    func ensureValidToken() throws -> String {
        loadFromKeychain()
        if isFresh, let t = accessToken { return t }
        return try refresh()
    }

    @discardableResult
    func refresh() throws -> String {
        if Date() < refreshCooldownUntil { throw TokenError.rateLimited }
        guard let oauth = Keychain.read(),
              let refreshToken = oauth["refreshToken"] as? String
        else { throw TokenError.noCredentials }

        var req = URLRequest(url: Config.tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": Config.clientID,
        ])

        let (data, resp) = try syncRequest(req)
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if code == 429 {
            let retry = (http?.value(forHTTPHeaderField: "Retry-After")).flatMap(Double.init) ?? 300
            refreshCooldownUntil = Date().addingTimeInterval(max(60, retry))
            throw TokenError.rateLimited
        }
        guard code == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = json["access_token"] as? String
        else {
            throw TokenError.refreshFailed("HTTP \(code)")
        }

        var updated = oauth
        updated["accessToken"] = newAccess
        if let newRefresh = json["refresh_token"] as? String { updated["refreshToken"] = newRefresh }
        if let expiresIn = json["expires_in"] as? Double {
            let exp = Date().addingTimeInterval(expiresIn)
            updated["expiresAt"] = exp.timeIntervalSince1970 * 1000.0
            expiresAt = exp
        }
        accessToken = newAccess
        Keychain.write(oauth: updated)
        return newAccess
    }
}

// MARK: - Usage client

final class UsageClient {
    let tokens = TokenManager()

    /// Back off after the usage endpoint returns 429 so polling doesn't keep the
    /// account-level rate limit hot (which would prevent it ever recovering).
    private var cooldownUntil = Date.distantPast

    enum FetchError: LocalizedError {
        case http(Int), rateLimited
        var errorDescription: String? {
            switch self {
            case .http(401), .http(403): return "Sign in to Claude Code again or connect Chrome."
            case .http(let c): return "Request failed (HTTP \(c))"
            case .rateLimited: return "Rate limited. Retrying automatically."
            }
        }
    }

    func readUsage(_ completion: @escaping (Result<UsageSnapshot, Error>) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            do { completion(.success(try self.fetch())) }
            catch { completion(.failure(error)) }
        }
    }

    private func fetch() throws -> UsageSnapshot {
        if Date() < cooldownUntil { throw FetchError.rateLimited }
        let token = try tokens.ensureValidToken()
        var data = try get(token: token)
        if data == nil {
            let fresh = try tokens.refresh()
            data = try get(token: fresh)
        }
        guard let payload = data else { throw FetchError.http(401) }
        return try QuotaParser.claude(payload)
    }

    private func get(token: String) throws -> Data? {
        var req = URLRequest(url: Config.usageURL)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(Config.oauthBeta, forHTTPHeaderField: "anthropic-beta")
        let (data, resp) = try syncRequest(req)
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if code == 401 { return nil }
        if code == 429 {
            let retry = (http?.value(forHTTPHeaderField: "Retry-After")).flatMap(Double.init) ?? 300
            cooldownUntil = Date().addingTimeInterval(max(120, retry))
            throw FetchError.rateLimited
        }
        guard code == 200 else {
            throw FetchError.http(code)
        }
        return data
    }

}

// MARK: - Synchronous HTTP helper (background thread only)

func syncRequest(_ req: URLRequest) throws -> (Data, URLResponse) {
    let sem = DispatchSemaphore(value: 0)
    var out: (Data, URLResponse)?
    var err: Error?
    var request = req
    request.timeoutInterval = 20
    URLSession.shared.dataTask(with: request) { d, r, e in
        if let d = d, let r = r { out = (d, r) } else { err = e }
        sem.signal()
    }.resume()
    sem.wait()
    if let out = out { return out }
    throw err ?? URLError(.badServerResponse)
}

// MARK: - Codex app-server client (JSON-RPC over stdio)

final class CodexClient {
    /// Locate a usable `codex` binary. Codex moved from Codex.app into ChatGPT.app
    /// and also ships as an npm CLI, so try several known locations plus $PATH.
    /// Override with the CODEX_PATH environment variable.
    static func resolveExecutable() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["CODEX_PATH"], !env.isEmpty {
            candidates.append(env)
        }
        for name in ["ChatGPT", "Codex"] {
            for directory in ["/Applications", NSHomeDirectory() + "/Applications"] {
                let resources = "\(directory)/\(name).app/Contents/Resources"
                candidates.append(contentsOf: [
                    resources + "/codex-cli/bin/codex",
                    resources + "/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                    resources + "/codex"
                ])
            }
        }
        candidates.append(NSHomeDirectory() + "/.local/bin/codex")
        candidates.append((NSHomeDirectory() as NSString).appendingPathComponent(".npm-global/bin/codex"))
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for dir in path.split(separator: ":") {
                candidates.append((String(dir) as NSString).appendingPathComponent("codex"))
            }
        }
        candidates.append(contentsOf: ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"])
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private let queue = DispatchQueue(label: "ClaudeUsageBar.CodexClient")
    private var process: Process?
    private var stdin: FileHandle?
    private var stdoutBuffer = Data()
    private var nextID = 1
    private var initialized = false
    private var pending: [Int: (Result<Any, Error>) -> Void] = [:]

    enum CodexError: LocalizedError {
        case notInstalled, stopped, exited(Int32), invalid, rpc(String), timeout
        var errorDescription: String? {
            switch self {
            case .notInstalled: return "Install ChatGPT or Codex, or select GPT in the Chrome extension."
            case .stopped: return "Codex server is offline"
            case .exited(let s): return "Codex server exited (\(s))"
            case .invalid: return "Invalid response from Codex"
            case .rpc(let m): return m
            case .timeout: return "Codex connection timed out"
            }
        }
    }

    func readUsage(_ completion: @escaping (Result<UsageSnapshot, Error>) -> Void) {
        queue.async {
            do {
                try self.startIfNeeded()
                self.initializeIfNeeded { result in
                    switch result {
                    case .success:
                        self.sendRequest(method: "account/rateLimits/read", params: NSNull()) { resp in
                            completion(resp.flatMap { value in Result { try QuotaParser.codex(value) } })
                        }
                    case .failure(let e): completion(.failure(e))
                    }
                }
            } catch { completion(.failure(error)) }
        }
    }

    func stop() {
        queue.sync {
            reset(with: CodexError.stopped)
        }
    }

    private func reset(with error: Error) {
        process?.terminationHandler = nil
        if process?.isRunning == true { process?.terminate() }
        process = nil
        stdin = nil
        initialized = false
        failPending(with: error)
    }

    private func startIfNeeded() throws {
        if let process, process.isRunning { return }
        guard let exe = Self.resolveExecutable() else { throw CodexError.notInstalled }
        let process = Process()
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = ["app-server", "--listen", "stdio://"]
        var environment = ProcessInfo.processInfo.environment
        // Finder launches with a short PATH. npm's codex launcher also needs node.
        let paths = [environment["PATH"] ?? "/usr/bin:/bin", URL(fileURLWithPath: exe).deletingLastPathComponent().path,
                     "/usr/local/bin", "/opt/homebrew/bin", NSHomeDirectory() + "/.local/bin"]
        environment["PATH"] = paths.joined(separator: ":")
        process.environment = environment
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self, weak process] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            self?.queue.async { [weak self, weak process] in
                guard let self, let process, self.process === process else { return }
                self.consume(data)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            if h.availableData.isEmpty { h.readabilityHandler = nil }
        }
        process.terminationHandler = { [weak self] p in
            self?.queue.async { [weak self] in
                guard let self, self.process === p else { return }
                self.reset(with: CodexError.exited(p.terminationStatus))
            }
        }
        try process.run()
        self.process = process
        stdin = inPipe.fileHandleForWriting
        stdoutBuffer.removeAll(keepingCapacity: true)
        initialized = false
    }

    private func initializeIfNeeded(_ completion: @escaping (Result<Void, Error>) -> Void) {
        if initialized { completion(.success(())); return }
        let params: [String: Any] = [
            "clientInfo": ["name": "ai-usage-bar", "title": "AI Usage Bar", "version": "0.3.0"],
            "capabilities": [:],
        ]
        sendRequest(method: "initialize", params: params) { result in
            switch result {
            case .success:
                do { try self.send(["method": "initialized"]); self.initialized = true; completion(.success(())) }
                catch { completion(.failure(error)) }
            case .failure(let e): completion(.failure(e))
            }
        }
    }

    private func sendRequest(method: String, params: Any, completion: @escaping (Result<Any, Error>) -> Void) {
        let id = nextID; nextID += 1
        pending[id] = completion
        queue.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.pending[id] != nil else { return }
            self.reset(with: CodexError.timeout)
        }
        do { try send(["id": id, "method": method, "params": params]) }
        catch { reset(with: error) }
    }

    private func send(_ object: [String: Any]) throws {
        guard let stdin else { throw CodexError.stopped }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try stdin.write(contentsOf: data)
    }

    private func consume(_ data: Data) {
        stdoutBuffer.append(data)
        while let nl = stdoutBuffer.firstRange(of: Data([0x0A])) {
            let line = stdoutBuffer[..<nl.lowerBound]
            stdoutBuffer.removeSubrange(...nl.lowerBound)
            guard !line.isEmpty else { continue }
            handleLine(Data(line))
        }
    }

    private func handleLine(_ data: Data) {
        guard let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = (msg["id"] as? NSNumber)?.intValue,
              let cb = pending.removeValue(forKey: id) else { return }
        if let err = msg["error"] as? [String: Any] {
            let message = (err["message"] as? String ?? "").lowercased()
            let needsLogin = ["login", "log in", "auth", "401", "api key"].contains { message.contains($0) }
            cb(.failure(CodexError.rpc(needsLogin ? "Sign in to Codex with ChatGPT." : "Could not load Codex usage")))
        } else if let result = msg["result"] {
            cb(.success(result))
        } else {
            cb(.failure(CodexError.invalid))
        }
    }

    private func failPending(with error: Error) {
        let cbs = Array(pending.values); pending.removeAll()
        cbs.forEach { $0(.failure(error)) }
    }

}

// MARK: - Segment drawing helper (shared)

enum Seg {
    static func color(remaining: Int) -> NSColor {
        switch remaining {
        case 0..<20: return .systemRed
        case 20..<50: return .systemOrange
        default:      return .systemGreen
        }
    }
    static func draw(in rect: NSRect, remaining: Int, count: Int, gap: CGFloat, hasData: Bool, stale: Bool = false) {
        let w = (rect.width - CGFloat(count - 1) * gap) / CGFloat(count)
        let active = hasData ? Int(ceil(Double(remaining) / 100 * Double(count))) : 0
        let col = stale ? NSColor.tertiaryLabelColor : color(remaining: remaining)
        for i in 0..<count {
            let seg = NSRect(x: rect.minX + CGFloat(i) * (w + gap), y: rect.minY, width: w, height: rect.height)
            let p = NSBezierPath(roundedRect: seg, xRadius: 2, yRadius: 2)
            (i < active ? col : NSColor.quaternaryLabelColor).setFill()
            p.fill()
        }
    }
}

func drawText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor, alignment: NSTextAlignment) {
    let style = NSMutableParagraphStyle()
    style.alignment = alignment
    style.lineBreakMode = .byTruncatingTail
    text.draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
}

// MARK: - Touch Bar view

final class ProviderTouchBarView: NSView {
    var providers: [ProviderUsage] = [] { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !providers.isEmpty else { return }
        let width = bounds.width / CGFloat(providers.count)
        for (index, provider) in providers.enumerated() {
            let x = CGFloat(index) * width
            if index > 0 {
                NSColor.tertiaryLabelColor.setFill()
                NSRect(x: x - 0.5, y: 6, width: 1, height: bounds.height - 12).fill()
            }
            drawSide(provider, rect: NSRect(x: x + 8, y: 0, width: width - 16, height: bounds.height))
        }
    }

    private func drawSide(_ provider: ProviderUsage, rect: NSRect) {
        let headerW: CGFloat = 50
        let title = provider.provider.shortLabel
        drawText(title, in: NSRect(x: rect.minX, y: rect.midY - 8, width: headerW, height: 16),
                 font: .systemFont(ofSize: 11, weight: .bold), color: .labelColor, alignment: .left)

        let bodyX = rect.minX + headerW + 6
        let bodyW = rect.maxX - bodyX
        guard let snap = provider.snapshot, provider.headline != nil else {
            let status = provider.stale ? "Waiting for an update" : provider.snapshot?.notice ?? provider.status
            drawText(status, in: NSRect(x: bodyX, y: rect.midY - 8, width: bodyW, height: 16),
                     font: .systemFont(ofSize: 10), color: .secondaryLabelColor, alignment: .left)
            return
        }
        let rows = snap.windows.prefix(2)
        let rowH: CGFloat = 11
        let gap: CGFloat = 4
        let totalH = CGFloat(rows.count) * (rowH + gap) - gap
        let topY = rect.midY - totalH / 2
        for (i, row) in rows.enumerated() {
            drawMiniRow(tag: row.scope ?? row.tag, usage: row,
                        rect: NSRect(x: bodyX, y: topY + CGFloat(i) * (rowH + gap), width: bodyW, height: rowH))
        }
    }

    private func drawMiniRow(tag: String, usage: UsageWindow?, rect: NSRect) {
        let tagW: CGFloat = 34
        let pctW: CGFloat = 30
        let spacing: CGFloat = 5
        drawText(tag, in: NSRect(x: rect.minX, y: rect.minY - 1, width: tagW, height: rect.height + 2),
                 font: .systemFont(ofSize: 9, weight: .medium), color: .secondaryLabelColor, alignment: .left)
        let barRect = NSRect(x: rect.minX + tagW + spacing, y: rect.minY + 1,
                             width: rect.width - tagW - pctW - spacing * 2, height: rect.height - 2)
        if barRect.width > 16 {
            Seg.draw(in: barRect, remaining: usage?.remainingPercent ?? 0, count: 8, gap: 2, hasData: usage != nil)
        }
        let pct = usage?.remainingText ?? "--"
        drawText(pct, in: NSRect(x: rect.maxX - pctW, y: rect.minY - 1, width: pctW, height: rect.height + 2),
                 font: .monospacedDigitSystemFont(ofSize: 9, weight: .regular), color: .secondaryLabelColor, alignment: .right)
    }
}

// MARK: - Dropdown view

final class ProviderUsageView: NSView {
    var providers: [ProviderUsage] = [] { didSet { needsDisplay = true } }

    private let df = UsageText.timestamp

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !providers.isEmpty else { return }
        let width = bounds.width / CGFloat(providers.count)
        for (index, provider) in providers.enumerated() {
            let x = CGFloat(index) * width
            if index > 0 {
                NSColor.separatorColor.setFill()
                NSRect(x: x - 0.5, y: 14, width: 1, height: bounds.height - 28).fill()
            }
            drawColumn(provider, rect: NSRect(x: x, y: 0, width: width, height: bounds.height))
        }
    }

    static let maxRows = 5

    func update(_ values: [ProviderUsage]) {
        let longest = values.map { $0.snapshot?.windows.count ?? 0 }.max() ?? 0
        let rows = min(Self.maxRows, max(1, longest))
        let size = NSSize(width: CGFloat(values.count) * 236, height: 58 + CGFloat(rows) * 48)
        if size != frame.size { setFrameSize(size) }
        providers = values
    }

    private func drawColumn(_ provider: ProviderUsage, rect: NSRect) {
        let x = rect.minX + 15
        let width = rect.width - 30
        let snapshot = provider.snapshot
        drawText(provider.provider.label, in: NSRect(x: x, y: 10, width: width, height: 18),
                 font: .systemFont(ofSize: 13, weight: .semibold), color: .labelColor, alignment: .left)
        if let snapshot {
            let source = provider.stale ? "Cached" : snapshot.source
            drawText(source, in: NSRect(x: x, y: 12, width: width, height: 16),
                     font: .systemFont(ofSize: 10, weight: .medium),
                     color: provider.stale ? .systemOrange : .secondaryLabelColor, alignment: .right)
        }
        guard let snapshot, !snapshot.windows.isEmpty else {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping
            let message = snapshot?.notice ?? provider.status
            message.draw(in: NSRect(x: x, y: 38, width: width, height: rect.height - 42),
                         withAttributes: [.font: NSFont.systemFont(ofSize: 12),
                                          .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])
            return
        }
        let count = snapshot.windows.count
        var subtitle = "Updated " + df.string(from: snapshot.fetchedAt)
        if provider.stale {
            subtitle = "Last synced " + df.string(from: snapshot.fetchedAt)
        } else if let notice = snapshot.notice {
            subtitle = notice
        } else if count > Self.maxRows {
            subtitle = "\(count) limits · See More Limits"
        }
        drawText(subtitle, in: NSRect(x: x, y: 29, width: width, height: 16),
                 font: .systemFont(ofSize: 10),
                 color: snapshot.notice != nil && !provider.stale ? .systemOrange : .secondaryLabelColor,
                 alignment: .left)
        for (index, row) in snapshot.windows.prefix(Self.maxRows).enumerated() {
            drawRow(row, stale: provider.stale, rect: NSRect(x: x, y: 52 + CGFloat(index) * 48, width: width, height: 45))
        }
    }

    private func drawRow(_ usage: UsageWindow, stale: Bool, rect: NSRect) {
        let labelRect = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: 16)
        drawText(usage.displayTitle, in: NSRect(x: rect.minX, y: rect.minY, width: rect.width - 82, height: 16),
                 font: .systemFont(ofSize: 11, weight: .semibold), color: .labelColor, alignment: .left)
        let percentage = usage.usedPercent == 100 ? "Limit reached" : "\(usage.remainingText) left"
        drawText(percentage, in: labelRect,
                 font: .monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                 color: stale ? .secondaryLabelColor : Seg.color(remaining: usage.remainingPercent), alignment: .right)
        let barRect = NSRect(x: rect.minX, y: rect.minY + 17, width: rect.width, height: 8)
        Seg.draw(in: barRect, remaining: usage.remainingPercent, count: 16, gap: 2, hasData: true, stale: stale)
        let reset = usage.resetLabel ?? usage.resetsAt.map { df.string(from: $0) }
        let detail = stale ? "Waiting for an update" : reset.map { "Resets " + $0 } ?? "Reset time unavailable"
        drawText(detail, in: NSRect(x: rect.minX, y: rect.minY + 27, width: rect.width, height: 15),
                 font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                 color: .secondaryLabelColor, alignment: .right)
    }
}

// MARK: - Demo data (for screenshots / preview)

enum DemoData {
    static func providers() -> [ProviderUsage] {
        let now = Date()
        let claude = UsageSnapshot(windows: [
            UsageWindow(title: "5 hours", usedPercent: 55, resetsAt: now.addingTimeInterval(7920)),
            UsageWindow(title: "Weekly", usedPercent: 12, resetsAt: now.addingTimeInterval(345600)),
            UsageWindow(title: "Weekly", usedPercent: 35, resetsAt: now.addingTimeInterval(345600), scope: "Sonnet")
        ], source: "Claude Code")
        let codex = UsageSnapshot(windows: [
            UsageWindow(title: "Weekly", usedPercent: 86, resetsAt: now.addingTimeInterval(183600))
        ], source: "Codex")
        let gemini = UsageSnapshot(windows: [
            UsageWindow(title: "5 hours", usedPercent: 26, resetsAt: now.addingTimeInterval(13500)),
            UsageWindow(title: "Weekly", usedPercent: 41, resetsAt: now.addingTimeInterval(250000))
        ], source: "Chrome")
        return [ProviderUsage(provider: .claude, snapshot: claude),
                ProviderUsage(provider: .codex, snapshot: codex),
                ProviderUsage(provider: .gemini, snapshot: gemini)]
    }
}

// MARK: - Preview canvas / menu-bar preview (for screenshots)

final class CanvasView: NSView {
    var background: NSColor = .clear
    let content: NSView

    init(content: NSView, background: NSColor) {
        self.content = content
        self.background = background
        super.init(frame: content.frame)
        addSubview(content)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        background.setFill()
        bounds.fill()
        super.draw(dirtyRect)
    }
}

final class MenuBarPreview: NSView {
    var providers: [ProviderUsage] = []
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let title = AppDelegate.statusTitle(for: providers, preview: true)
        let size = title.size()
        let x = (bounds.width - size.width) / 2
        let y = (bounds.height - size.height) / 2
        title.draw(at: NSPoint(x: x, y: y))
    }
}

// MARK: - Offscreen screenshot rendering

enum Screenshot {
    static func renderAll(toDirectory dir: String) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let providers = DemoData.providers()
        let dropdown = ProviderUsageView(frame: NSRect(x: 0, y: 0, width: 660, height: 138))
        dropdown.update(providers)
        write(CanvasView(content: dropdown, background: .windowBackgroundColor),
              to: dir, name: "dropdown.png")

        let touch = ProviderTouchBarView(frame: NSRect(x: 0, y: 0, width: 660, height: 30))
        touch.providers = providers
        write(CanvasView(content: touch, background: .black), to: dir, name: "touchbar.png")

        let menubar = MenuBarPreview(frame: NSRect(x: 0, y: 0, width: 410, height: 28))
        menubar.providers = providers
        write(CanvasView(content: menubar, background: NSColor(white: 0.13, alpha: 1)),
              to: dir, name: "menubar.png")

        FileHandle.standardError.write(Data("Rendered screenshots to \(dir)\n".utf8))
    }

    private static func write(_ view: NSView, to dir: String, name: String) {
        view.appearance = NSAppearance(named: .darkAqua)
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        // Render at 2x for crisp output.
        guard let scaled = scale2x(rep, size: view.bounds.size),
              let png = scaled.representation(using: .png, properties: [:]) else { return }
        let path = (dir as NSString).appendingPathComponent(name)
        try? png.write(to: URL(fileURLWithPath: path))
    }

    private static func scale2x(_ rep: NSBitmapImageRep, size: NSSize) -> NSBitmapImageRep? {
        let w = Int(size.width * 2), h = Int(size.height * 2)
        guard let out = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return rep }
        out.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: rep.cgImage!, size: size).draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return out
    }
}

// MARK: - App icon rendering

/// Draws the app icon: a graphite rounded-square with a green segmented battery.
final class AppIconView: NSView {
    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        let s = r.width

        // Rounded-square background with a vertical graphite gradient (Apple's
        // superellipse-ish corner radius is ~22.37% of the icon size).
        let corner = s * 0.2237
        let bg = NSBezierPath(roundedRect: r, xRadius: corner, yRadius: corner)
        bg.addClip()
        let gradient = NSGradient(colors: [
            NSColor(calibratedRed: 0.20, green: 0.23, blue: 0.27, alpha: 1),
            NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.13, alpha: 1),
        ])
        gradient?.draw(in: bg, angle: -90)

        // Battery body, centered.
        let bodyW = s * 0.60, bodyH = s * 0.34
        let bodyRect = NSRect(x: r.midX - bodyW / 2 - s * 0.02,
                              y: r.midY - bodyH / 2, width: bodyW, height: bodyH)
        let bodyCorner = bodyH * 0.26
        let line = s * 0.028

        // Terminal nub on the right.
        let nubW = s * 0.035, nubH = bodyH * 0.42
        let nub = NSBezierPath(roundedRect: NSRect(x: bodyRect.maxX + line * 0.9,
                                                   y: r.midY - nubH / 2, width: nubW, height: nubH),
                               xRadius: nubW * 0.4, yRadius: nubW * 0.4)
        NSColor.white.setFill()
        nub.fill()

        // Battery outline.
        let body = NSBezierPath(roundedRect: bodyRect, xRadius: bodyCorner, yRadius: bodyCorner)
        body.lineWidth = line
        NSColor.white.setStroke()
        body.stroke()

        // Inner segments: fill 3 of 4 green.
        let pad = line * 1.4
        let inner = bodyRect.insetBy(dx: pad, dy: pad)
        let count = 4, filled = 3
        let gap = inner.width * 0.05
        let segW = (inner.width - CGFloat(count - 1) * gap) / CGFloat(count)
        for i in 0..<count {
            let seg = NSRect(x: inner.minX + CGFloat(i) * (segW + gap), y: inner.minY,
                             width: segW, height: inner.height)
            let p = NSBezierPath(roundedRect: seg, xRadius: segW * 0.22, yRadius: segW * 0.22)
            (i < filled ? NSColor.systemGreen : NSColor(white: 1, alpha: 0.18)).setFill()
            p.fill()
        }
    }
}

enum AppIcon {
    /// Render the icon at `size`px into a PNG at `path`.
    static func render(to path: String, size: CGFloat = 1024) {
        let view = AppIconView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
        FileHandle.standardError.write(Data("Rendered app icon to \(path)\n".utf8))
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSTouchBarDelegate {
    private let client = UsageClient()
    private let codexClient = CodexClient()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let menuUsageView = ProviderUsageView(frame: NSRect(x: 0, y: 0, width: 660, height: 138))
    private let touchUsageView = ProviderTouchBarView(frame: NSRect(x: 0, y: 0, width: 660, height: 30))
    private var touchBarPanel: TouchBarHostPanel?
    private var timer: Timer?
    private var inFlight: Set<Provider> = []
    private var local: [Provider: UsageSnapshot] = [:]
    private var web: [Provider: UsageSnapshot] = [:]
    private var errors: [Provider: String] = [:]
    private var hidden = Set((UserDefaults.standard.stringArray(forKey: "hiddenProviders") ?? [])
        .compactMap(Provider.init(rawValue:)))
    private let visibilityMenu = NSMenu()
    private let moreItem = NSMenuItem(title: "More Limits", action: nil, keyEquivalent: "")
    private let demo: Bool

    init(demo: Bool = false) {
        self.demo = demo
        super.init()
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if hidden.count == Provider.allCases.count { hidden = [] }
        updateUsagePresentation()
        configureMenu()
        configureTouchBar()
        guard !demo else { return }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(browserDidUpdate(_:)), name: BrowserBridge.notificationName,
            object: nil, suspensionBehavior: .coalesce)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake(_:)),
                                                         name: NSWorkspace.didWakeNotification, object: nil)
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: Config.pollInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    @objc private func wake(_ notification: Notification) { refresh() }

    func applicationWillTerminate(_ note: Notification) {
        timer?.invalidate()
        codexClient.stop()
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private func configureMenu() {
        menu.delegate = self
        let usageItem = NSMenuItem()
        usageItem.view = menuUsageView
        menu.addItem(usageItem)
        menu.addItem(moreItem)
        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Refresh Now", action: #selector(refreshFromMenu), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let visibility = NSMenuItem(title: "Show Services", action: nil, keyEquivalent: "")
        visibility.submenu = visibilityMenu
        visibilityMenu.autoenablesItems = false
        menu.addItem(visibility)
        let pages = NSMenuItem(title: "Open Usage Page", action: nil, keyEquivalent: "")
        let pagesMenu = NSMenu()
        pages.submenu = pagesMenu
        menu.addItem(pages)
        for provider in Provider.allCases {
            let option = NSMenuItem(title: provider.label, action: #selector(toggleProvider(_:)), keyEquivalent: "")
            option.representedObject = provider.rawValue
            option.target = self
            visibilityMenu.addItem(option)
            let page = NSMenuItem(title: provider.label, action: #selector(openUsagePage(_:)), keyEquivalent: "")
            page.representedObject = provider.rawValue
            page.target = self
            pagesMenu.addItem(page)
        }
        updateVisibilityMenu()

        let setupItem = NSMenuItem(title: "Connect Chrome Extension…", action: #selector(setUpBrowser), keyEquivalent: "")
        setupItem.target = self
        if !demo { menu.addItem(setupItem) }
        menu.addItem(.separator())

        let touchBarItem = NSMenuItem(title: "Show Touch Bar", action: #selector(showTouchBar), keyEquivalent: "t")
        touchBarItem.target = self
        menu.addItem(touchBarItem)

        let quitItem = NSMenuItem(title: "Quit AI Usage Bar", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshBrowserData()
        NSApp.activate(ignoringOtherApps: true)
    }
    func menuDidClose(_ menu: NSMenu) { showTouchBar() }

    private func configureTouchBar() {
        let touchBar = NSTouchBar()
        touchBar.delegate = self
        touchBar.defaultItemIdentifiers = [.usage]
        touchBar.customizationIdentifier = NSTouchBar.CustomizationIdentifier("com.claudeusagebar.touchbar")

        let hostView = TouchBarHostView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        hostView.touchBar = touchBar

        let panel = TouchBarHostPanel(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
        panel.contentView = hostView
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.alphaValue = 0.01
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.level = .floating
        positionTouchBarPanel(panel)
        touchBarPanel = panel
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        guard identifier == .usage else { return nil }
        let item = NSCustomTouchBarItem(identifier: identifier)
        item.view = touchUsageView
        return item
    }

    @objc private func refreshFromMenu() {
        if !demo { refresh() }
    }

    private func updateVisibilityMenu() {
        for item in visibilityMenu.items {
            guard let key = item.representedObject as? String, let provider = Provider(rawValue: key) else { continue }
            item.state = hidden.contains(provider) ? .off : .on
            item.isEnabled = hidden.contains(provider) || hidden.count < Provider.allCases.count - 1
        }
    }

    @objc private func toggleProvider(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String, let provider = Provider(rawValue: key) else { return }
        if hidden.contains(provider) {
            hidden.remove(provider)
        } else if hidden.count < Provider.allCases.count - 1 {
            hidden.insert(provider)
        }
        if !demo { UserDefaults.standard.set(hidden.map(\.rawValue), forKey: "hiddenProviders") }
        updateVisibilityMenu()
        updateUsagePresentation()
        if !demo && !hidden.contains(provider) { refresh() }
    }

    @objc private func setUpBrowser() {
        let alert = NSAlert()
        let extensionFolder = Bundle.main.resourceURL?.appendingPathComponent("Gemini Chrome Extension", isDirectory: true)
        guard let extensionFolder, FileManager.default.fileExists(atPath: extensionFolder.path),
              let executable = Bundle.main.executableURL else {
            alert.messageText = "Build AI Usage Bar first"
            alert.informativeText = "Run scripts/build-app.sh, then open the app in the build folder."
            alert.addButton(withTitle: "Close")
            alert.runModal()
            return
        }
        do {
            try BrowserBridge.registerChromeHost(executable: executable)
            alert.messageText = "Connect AI Usage Bar to Chrome"
            alert.informativeText = "Open chrome://extensions. If the extension is installed, click Reload. Otherwise, enable Developer mode, click Load unpacked and select the Gemini Chrome Extension folder.\n\nClick the extension icon, choose a service and keep its usage tab open. Chrome asks for permission separately for Claude and GPT."
            alert.addButton(withTitle: "Show Extension Folder")
            alert.addButton(withTitle: "Close")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([extensionFolder])
            }
        } catch {
            alert.messageText = "Could not connect to Chrome"
            alert.informativeText = "Could not register the extension. Check that Chrome is installed and the NativeMessagingHosts folder is writable."
            alert.addButton(withTitle: "Close")
            alert.runModal()
        }
    }

    @objc private func openUsagePage(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String, let provider = Provider(rawValue: key) else { return }
        let workspace = NSWorkspace.shared
        if let chrome = workspace.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
            workspace.open([provider.usageURL], withApplicationAt: chrome,
                           configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        } else {
            workspace.open(provider.usageURL)
        }
    }

    @objc private func browserDidUpdate(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.refreshBrowserData() }
    }

    private func refreshBrowserData() {
        guard !demo else { return }
        for provider in Provider.allCases {
            web[provider] = BrowserBridge.readUsage(for: provider)
        }
        updateUsagePresentation()
    }

    @objc private func showTouchBar() {
        guard let panel = touchBarPanel, let hostView = panel.contentView else { return }
        positionTouchBarPanel(panel)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(hostView)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func positionTouchBarPanel(_ panel: NSPanel) {
        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1, height: 1)
        panel.setFrameOrigin(NSPoint(x: frame.maxX - 1, y: frame.maxY - 1))
    }

    private func refresh() {
        refreshBrowserData()
        for provider in [Provider.claude, .codex] where !hidden.contains(provider) {
            guard inFlight.insert(provider).inserted else { continue }
            let completion: (Result<UsageSnapshot, Error>) -> Void = { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.inFlight.remove(provider)
                    switch result {
                    case .success(let snapshot):
                        self.local[provider] = snapshot
                        self.errors[provider] = nil
                    case .failure(let error):
                        let reason = (error as? LocalizedError)?.errorDescription
                        self.errors[provider] = reason.flatMap { UsageText.containsHan($0) ? nil : $0 }
                            ?? "Unable to refresh. Check your connection and try again."
                    }
                    self.updateUsagePresentation()
                }
            }
            if provider == .claude {
                client.readUsage(completion)
            } else {
                codexClient.readUsage(completion)
            }
        }
    }

    private func updateUsagePresentation() {
        let all = demo ? DemoData.providers() : Provider.allCases.map {
            ProviderUsage.resolve($0, local: local[$0], error: errors[$0], web: web[$0])
        }
        let providers = all.filter { !hidden.contains($0.provider) }
        menuUsageView.update(providers)
        touchUsageView.providers = providers
        let extra = NSMenu()
        for provider in providers {
            let windows = provider.snapshot?.windows ?? []
            for window in windows.dropFirst(ProviderUsageView.maxRows) {
                let reset = window.resetLabel ?? window.resetsAt.map { UsageText.timestamp.string(from: $0) }
                let suffix = provider.stale ? " · Cached" : reset.map { " · Resets \($0)" } ?? ""
                let line = "\(provider.provider.label) · \(window.displayTitle) · \(window.remainingText) left\(suffix)"
                extra.addItem(withTitle: line, action: nil, keyEquivalent: "")
            }
        }
        moreItem.submenu = extra
        moreItem.isHidden = extra.items.isEmpty
        guard let button = statusItem.button else { return }
        button.image = nil
        button.imagePosition = .noImage
        button.attributedTitle = Self.statusTitle(for: providers)
        button.toolTip = providers.map(tooltip).joined(separator: "\n")
        button.setAccessibilityLabel(button.toolTip)
    }

    static func statusTitle(for providers: [ProviderUsage], preview: Bool = false) -> NSAttributedString {
        let title = NSMutableAttributedString()
        let font = NSFont.systemFont(ofSize: 12)
        for (index, provider) in providers.enumerated() {
            let prefix = index == 0 ? "" : "   "
            let mark = provider.stale ? "*" : (provider.snapshot?.notice != nil ? "!" : "")
            let label = prefix + provider.provider.shortLabel + mark + " "
            title.append(NSAttributedString(string: label, attributes: [.font: font]))
            guard let window = provider.headline else {
                title.append(NSAttributedString(string: "--", attributes: [.font: font]))
                continue
            }
            let tag = window.scope == nil ? window.tag : "model"
            title.append(NSAttributedString(string: tag + " ", attributes: [.font: NSFont.systemFont(ofSize: 10)]))
            if let base = NSImage(systemSymbolName: batterySymbol(for: window.remainingPercent), accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                let image = base.withSymbolConfiguration(cfg) ?? base
                let attachment = NSTextAttachment()
                if preview {
                    attachment.image = NSImage(size: image.size, flipped: false) { rect in
                        image.draw(in: rect)
                        NSColor.white.set()
                        rect.fill(using: .sourceAtop)
                        return true
                    }
                } else {
                    image.isTemplate = true
                    attachment.image = image
                }
                attachment.bounds = CGRect(x: 0, y: -2.5, width: image.size.width, height: image.size.height)
                title.append(NSAttributedString(attachment: attachment))
            }
            title.append(NSAttributedString(string: " " + window.remainingText,
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)]))
        }
        if preview {
            title.addAttribute(.foregroundColor, value: NSColor.white, range: NSRange(location: 0, length: title.length))
        }
        return title
    }

    private func tooltip(_ provider: ProviderUsage) -> String {
        let label = provider.provider.label
        guard let snapshot = provider.snapshot else { return "\(label) · \(provider.status)" }
        let details = snapshot.windows.map { "\($0.displayTitle) \($0.remainingText)" }
        let state = provider.stale ? ["Cached", provider.status] : [snapshot.source]
        let fields = [label] + state + [snapshot.notice].compactMap { $0 } + details
        return fields.joined(separator: " · ")
    }

    static func batterySymbol(for remaining: Int) -> String {
        switch remaining {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default:    return "battery.100percent"
        }
    }
}

private final class TouchBarHostPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class TouchBarHostView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

private extension NSTouchBarItem.Identifier {
    static let usage = NSTouchBarItem.Identifier("com.claudeusagebar.usage")
}

// MARK: - Entry

if BrowserBridge.handleChromeInvocation(arguments: CommandLine.arguments) {
    exit(0)
}

let env = ProcessInfo.processInfo.environment

if let renderDir = env["AI_USAGE_RENDER"], !renderDir.isEmpty {
    // Offscreen render mode: generate the README screenshots, then exit.
    _ = NSApplication.shared           // initialize AppKit for drawing
    Screenshot.renderAll(toDirectory: renderDir)
    exit(0)
}

if let iconPath = env["AI_USAGE_ICON"], !iconPath.isEmpty {
    // Icon render mode: draw the 1024px app icon PNG, then exit.
    _ = NSApplication.shared
    AppIcon.render(to: iconPath)
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate(demo: env["AI_USAGE_DEMO"] == "1")
app.delegate = delegate
app.run()
