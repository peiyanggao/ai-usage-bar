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
            case .noCredentials: return "未登录 Claude Code"
            case .refreshFailed(let m): return "刷新令牌失败：\(m)"
            case .rateLimited: return "刷新被限流，稍后重试"
            }
        }
    }

    var isFresh: Bool {
        accessToken != nil && Date() < expiresAt.addingTimeInterval(-Config.refreshSkew)
    }

    func loadFromKeychain() {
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
            let msg = String(data: data, encoding: .utf8) ?? "unknown"
            throw TokenError.refreshFailed("HTTP \(code): \(msg.prefix(120))")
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

// MARK: - Usage model

struct UsageWindow {
    var title: String
    var usedPercent: Double
    var resetsAt: Date?
    var resetLabel: String? = nil
    var remainingPercent: Int { max(0, min(100, Int((100 - usedPercent).rounded()))) }
}

struct UsageSnapshot {
    var fiveHour: UsageWindow?
    var weekly: UsageWindow?
    var weeklyOpus: UsageWindow?
    var fetchedAt = Date()
}

struct ProviderUsage {
    let label: String
    let snapshot: UsageSnapshot?
    var status = "正在读取额度…"
    var stale = false

    var headline: (remaining: Int, tag: String)? {
        if let window = snapshot?.fiveHour { return (window.remainingPercent, "5h") }
        if let window = snapshot?.weekly { return (window.remainingPercent, "周") }
        return nil
    }
}

// MARK: - Usage client

final class UsageClient {
    let tokens = TokenManager()

    /// Back off after the usage endpoint returns 429 so polling doesn't keep the
    /// account-level rate limit hot (which would prevent it ever recovering).
    private var cooldownUntil = Date.distantPast

    enum FetchError: LocalizedError {
        case http(Int, String), rateLimited
        var errorDescription: String? {
            switch self {
            case .http(let c, _): return "请求失败（HTTP \(c)）"
            case .rateLimited: return "用量接口限流，稍后自动重试"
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
        guard let payload = data else { throw FetchError.http(401, "unauthorized") }
        return Self.parse(payload)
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
            throw FetchError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    static func parse(_ data: Data) -> UsageSnapshot {
        let dbg = (NSHomeDirectory() as NSString).appendingPathComponent(".claude-usage-debug.json")
        try? data.write(to: URL(fileURLWithPath: dbg))

        var snap = UsageSnapshot()
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return snap }

        var candidates: [(key: String, obj: [String: Any])] = []
        func collect(_ dict: [String: Any], depth: Int) {
            for (k, v) in dict {
                guard let obj = v as? [String: Any] else { continue }
                if hasUsage(obj) { candidates.append((k, obj)) }
                else if depth < 2 { collect(obj, depth: depth + 1) }
            }
        }
        collect(root, depth: 0)

        for (key, obj) in candidates {
            let used = usedValue(obj)
            let reset = resetValue(obj)
            let k = key.lowercased()
            if k.contains("opus") {
                snap.weeklyOpus = UsageWindow(title: "周 · Opus", usedPercent: used, resetsAt: reset)
            } else if k.contains("five") || k.contains("5") || k.contains("hour") || k.contains("session") {
                snap.fiveHour = UsageWindow(title: "5 小时", usedPercent: used, resetsAt: reset)
            } else if k.contains("seven") || k.contains("week") || k.contains("7") || k.contains("day") {
                if snap.weekly == nil {
                    snap.weekly = UsageWindow(title: "周限额", usedPercent: used, resetsAt: reset)
                } else {
                    snap.weeklyOpus = UsageWindow(title: "周 · Opus", usedPercent: used, resetsAt: reset)
                }
            }
        }
        return snap
    }

    private static func hasUsage(_ obj: [String: Any]) -> Bool {
        for key in ["utilization", "used_percent", "usedPercent", "percent_used", "percent", "used"] {
            if numeric(obj[key]) != nil { return true }
        }
        return false
    }

    private static func usedValue(_ obj: [String: Any]) -> Double {
        var used = 0.0
        for key in ["utilization", "used_percent", "usedPercent", "percent_used", "percent", "used"] {
            if let v = numeric(obj[key]) { used = v; break }
        }
        if used > 0, used <= 1.0 { used *= 100 }
        return used
    }

    private static func resetValue(_ obj: [String: Any]) -> Date? {
        for key in ["resets_at", "resetsAt", "reset_at", "reset", "resets"] {
            if let r = date(obj[key]) { return r }
        }
        return nil
    }

    private static func numeric(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    private static func date(_ any: Any?) -> Date? {
        if let n = numeric(any) {
            return Date(timeIntervalSince1970: n > 1_000_000_000_000 ? n / 1000 : n)
        }
        if let s = any as? String {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: s) { return d }
            iso.formatOptions = [.withInternetDateTime]
            return iso.date(from: s)
        }
        return nil
    }
}

// MARK: - Synchronous HTTP helper (background thread only)

func syncRequest(_ req: URLRequest) throws -> (Data, URLResponse) {
    let sem = DispatchSemaphore(value: 0)
    var out: (Data, URLResponse)?
    var err: Error?
    URLSession.shared.dataTask(with: req) { d, r, e in
        if let d = d, let r = r { out = (d, r) } else { err = e }
        sem.signal()
    }.resume()
    sem.wait()
    if let out = out { return out }
    throw err ?? URLError(.badServerResponse)
}

// MARK: - Usage view (Codex-style two-row segmented bars)

final class UsageView: NSView {
    var snapshot: UsageSnapshot? { didSet { needsDisplay = true } }
    var statusText = "正在读取额度…" { didSet { needsDisplay = true } }

    private let compact: Bool
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    init(frame: NSRect, compact: Bool = false) {
        self.compact = compact
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        guard let snapshot else {
            drawText(statusText, rect: bounds.insetBy(dx: 12, dy: 8),
                     font: .systemFont(ofSize: compact ? 11 : 12),
                     color: .secondaryLabelColor, alignment: .center)
            return
        }

        let inset: CGFloat = compact ? 6 : 12
        let gap: CGFloat = compact ? 3 : 7
        let rows: [(String, UsageWindow?)] = [("5 小时", snapshot.fiveHour), ("周限额", snapshot.weekly)]
        let availableHeight = bounds.height - inset * 2 - gap * CGFloat(rows.count - 1)
        let rowHeight = availableHeight / CGFloat(rows.count)
        for (i, row) in rows.enumerated() {
            let y = inset + (rowHeight + gap) * CGFloat(i)
            drawRow(title: row.0, usage: row.1,
                    rect: NSRect(x: inset, y: y, width: bounds.width - inset * 2, height: rowHeight))
        }
    }

    private func drawRow(title: String, usage: UsageWindow?, rect: NSRect) {
        let titleWidth: CGFloat = compact ? 42 : 54
        let detailWidth: CGFloat = compact ? 128 : 176
        let spacing: CGFloat = compact ? 5 : 8
        let barRect = NSRect(
            x: rect.minX + titleWidth + spacing,
            y: rect.minY + (compact ? 5 : 8),
            width: rect.width - titleWidth - detailWidth - spacing * 2,
            height: compact ? 9 : 12
        )

        drawText(title,
                 rect: NSRect(x: rect.minX, y: rect.minY + (compact ? 1 : 4), width: titleWidth, height: 18),
                 font: .systemFont(ofSize: compact ? 10 : 12, weight: .semibold),
                 color: .labelColor, alignment: .left)

        let remaining = usage?.remainingPercent ?? 0
        drawSegments(in: barRect, remainingPercent: remaining, hasData: usage != nil)

        let detail: String
        if let usage {
            let reset = usage.resetsAt.map { "重置 \(dateFormatter.string(from: $0))" } ?? "重置时间未知"
            detail = "\(usage.remainingPercent)% 剩余  ·  \(reset)"
        } else {
            detail = "无数据"
        }
        drawText(detail,
                 rect: NSRect(x: barRect.maxX + spacing, y: rect.minY + (compact ? 1 : 4), width: detailWidth, height: 18),
                 font: .monospacedDigitSystemFont(ofSize: compact ? 9 : 11, weight: .regular),
                 color: .secondaryLabelColor, alignment: .right)
    }

    private func drawSegments(in rect: NSRect, remainingPercent: Int, hasData: Bool) {
        let segmentCount = compact ? 10 : 20
        let segmentGap: CGFloat = compact ? 2 : 2.5
        let segmentWidth = (rect.width - CGFloat(segmentCount - 1) * segmentGap) / CGFloat(segmentCount)
        let activeCount = hasData ? Int(ceil(Double(remainingPercent) / 100 * Double(segmentCount))) : 0
        let activeColor: NSColor
        switch remainingPercent {
        case 0..<20: activeColor = .systemRed
        case 20..<50: activeColor = .systemOrange
        default: activeColor = .systemGreen
        }
        for index in 0..<segmentCount {
            let segment = NSRect(
                x: rect.minX + CGFloat(index) * (segmentWidth + segmentGap),
                y: rect.minY, width: segmentWidth, height: rect.height)
            let path = NSBezierPath(roundedRect: segment, xRadius: 2, yRadius: 2)
            (index < activeCount ? activeColor : NSColor.quaternaryLabelColor).setFill()
            path.fill()
        }
    }

    private func drawText(_ text: String, rect: NSRect, font: NSFont, color: NSColor, alignment: NSTextAlignment) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        text.draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }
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
        candidates.append("/Applications/Codex.app/Contents/Resources/codex")
        candidates.append("/Applications/ChatGPT.app/Contents/Resources/codex")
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
        case notInstalled, stopped, exited(Int32), invalid, rpc(String), parse
        var errorDescription: String? {
            switch self {
            case .notInstalled: return "未找到 codex（Codex.app / ChatGPT.app / CLI）"
            case .stopped: return "Codex app-server 未运行"
            case .exited(let s): return "Codex app-server 退出（\(s)）"
            case .invalid: return "Codex 返回无效响应"
            case .rpc(let m): return m
            case .parse: return "Codex 额度解析失败"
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
                            completion(resp.flatMap { value in Result { try Self.parse(value) } })
                        }
                    case .failure(let e): completion(.failure(e))
                    }
                }
            } catch { completion(.failure(error)) }
        }
    }

    func stop() {
        queue.sync {
            process?.terminationHandler = nil
            process?.terminate()
            process = nil; stdin = nil; initialized = false
        }
    }

    private func startIfNeeded() throws {
        if let process, process.isRunning { return }
        guard let exe = Self.resolveExecutable() else { throw CodexError.notInstalled }
        let process = Process()
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            self?.queue.async { self?.consume(d) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in _ = h.availableData }
        process.terminationHandler = { [weak self] p in
            self?.queue.async {
                guard self?.process === p else { return }
                self?.process = nil; self?.stdin = nil; self?.initialized = false
                self?.failPending(with: CodexError.exited(p.terminationStatus))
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
            "clientInfo": ["name": "ai-usage-bar", "title": "AI Usage Bar", "version": "0.1.0"],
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
        do { try send(["id": id, "method": method, "params": params]) }
        catch { pending.removeValue(forKey: id); completion(.failure(error)) }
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
            cb(.failure(CodexError.rpc(err["message"] as? String ?? "未知 JSON-RPC 错误")))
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

    private static func parse(_ result: Any) throws -> UsageSnapshot {
        guard let root = result as? [String: Any] else { throw CodexError.parse }
        let limits: [String: Any]?
        if let buckets = root["rateLimitsByLimitId"] as? [String: Any],
           let codex = buckets["codex"] as? [String: Any] { limits = codex }
        else { limits = root["rateLimits"] as? [String: Any] }
        guard let limits else { throw CodexError.parse }

        struct W { let used: Int; let reset: Date?; let dur: Int? }
        let windows = ["primary", "secondary"].compactMap { key -> W? in
            guard let v = limits[key] as? [String: Any], let used = int(v["usedPercent"]) else { return nil }
            return W(used: used,
                     reset: int(v["resetsAt"]).map { Date(timeIntervalSince1970: TimeInterval($0)) },
                     dur: int(v["windowDurationMins"]))
        }
        // Codex may return only one window now (e.g. weekly-only with secondary=null),
        // so accept 1+. Classify each by its window duration: <= 6h is the 5-hour
        // window, anything longer is the weekly limit.
        guard !windows.isEmpty else { throw CodexError.parse }

        var snap = UsageSnapshot()
        for w in windows {
            guard let d = w.dur else { continue }
            if d <= 360 {
                snap.fiveHour = UsageWindow(title: "5 小时", usedPercent: Double(w.used), resetsAt: w.reset)
            } else {
                snap.weekly = UsageWindow(title: "周限额", usedPercent: Double(w.used), resetsAt: w.reset)
            }
        }
        // Fallback when durations are missing: shortest -> 5h, next -> weekly.
        if snap.fiveHour == nil, snap.weekly == nil {
            let sorted = windows.sorted { ($0.dur ?? .max) < ($1.dur ?? .max) }
            if let first = sorted.first {
                snap.fiveHour = UsageWindow(title: "5 小时", usedPercent: Double(first.used), resetsAt: first.reset)
            }
            if sorted.count > 1 {
                snap.weekly = UsageWindow(title: "周限额", usedPercent: Double(sorted[1].used), resetsAt: sorted[1].reset)
            }
        }
        return snap
    }

    private static func int(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        return nil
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
    static func draw(in rect: NSRect, remaining: Int, count: Int, gap: CGFloat, hasData: Bool) {
        let w = (rect.width - CGFloat(count - 1) * gap) / CGFloat(count)
        let active = hasData ? Int(ceil(Double(remaining) / 100 * Double(count))) : 0
        let col = color(remaining: remaining)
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
        let headerW: CGFloat = 72
        let title = provider.label + (provider.stale ? "*" : "")
        drawText(title, in: NSRect(x: rect.minX, y: rect.midY - 8, width: headerW, height: 16),
                 font: .systemFont(ofSize: 11, weight: .bold), color: .labelColor, alignment: .left)

        let bodyX = rect.minX + headerW + 6
        let bodyW = rect.maxX - bodyX
        guard let snap = provider.snapshot, provider.headline != nil else {
            drawText(provider.status, in: NSRect(x: bodyX, y: rect.midY - 8, width: bodyW, height: 16),
                     font: .systemFont(ofSize: 10), color: .secondaryLabelColor, alignment: .left)
            return
        }
        let rows: [(String, UsageWindow?)] = [("5h", snap.fiveHour), ("周", snap.weekly)]
        let rowH: CGFloat = 11
        let gap: CGFloat = 4
        let totalH = rowH * 2 + gap
        let topY = rect.midY - totalH / 2
        for (i, row) in rows.enumerated() {
            drawMiniRow(tag: row.0, usage: row.1,
                        rect: NSRect(x: bodyX, y: topY + CGFloat(i) * (rowH + gap), width: bodyW, height: rowH))
        }
    }

    private func drawMiniRow(tag: String, usage: UsageWindow?, rect: NSRect) {
        let tagW: CGFloat = 20
        let pctW: CGFloat = 30
        let spacing: CGFloat = 5
        drawText(tag, in: NSRect(x: rect.minX, y: rect.minY - 1, width: tagW, height: rect.height + 2),
                 font: .systemFont(ofSize: 9, weight: .medium), color: .secondaryLabelColor, alignment: .left)
        let barRect = NSRect(x: rect.minX + tagW + spacing, y: rect.minY + 1,
                             width: rect.width - tagW - pctW - spacing * 2, height: rect.height - 2)
        if barRect.width > 16 {
            Seg.draw(in: barRect, remaining: usage?.remainingPercent ?? 0, count: 8, gap: 2, hasData: usage != nil)
        }
        let pct = usage.map { "\($0.remainingPercent)%" } ?? "--"
        drawText(pct, in: NSRect(x: rect.maxX - pctW, y: rect.minY - 1, width: pctW, height: rect.height + 2),
                 font: .monospacedDigitSystemFont(ofSize: 9, weight: .regular), color: .secondaryLabelColor, alignment: .right)
    }
}

// MARK: - Dropdown view

final class ProviderUsageView: NSView {
    var providers: [ProviderUsage] = [] { didSet { needsDisplay = true } }

    private let df: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M/d HH:mm"
        return f
    }()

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

    private func drawColumn(_ provider: ProviderUsage, rect: NSRect) {
        let inset: CGFloat = 16
        let x = rect.minX + inset
        let w = rect.width - inset * 2
        drawText(provider.label, in: NSRect(x: x, y: 12, width: w, height: 18),
                 font: .systemFont(ofSize: 12, weight: .bold), color: .labelColor, alignment: .left)
        if provider.stale, let snapshot = provider.snapshot {
            drawText("缓存 · \(df.string(from: snapshot.fetchedAt))",
                     in: NSRect(x: x, y: 13, width: w, height: 16),
                     font: .systemFont(ofSize: 10), color: .secondaryLabelColor, alignment: .right)
        }

        guard let snap = provider.snapshot, provider.headline != nil else {
            drawText(provider.status, in: NSRect(x: x, y: rect.midY - 8, width: w, height: 16),
                     font: .systemFont(ofSize: 11), color: .secondaryLabelColor, alignment: .left)
            return
        }
        let rows: [(String, UsageWindow?)] = [("5 小时", snap.fiveHour), ("周限额", snap.weekly)]
        let rowH: CGFloat = 45
        let top: CGFloat = 37
        for (i, r) in rows.enumerated() {
            drawRow(tag: r.0, usage: r.1, rect: NSRect(x: x, y: top + CGFloat(i) * rowH, width: w, height: rowH))
        }
    }

    private func drawRow(tag: String, usage: UsageWindow?, rect: NSRect) {
        let labelRect = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: 16)
        drawText(tag, in: labelRect,
                 font: .systemFont(ofSize: 11, weight: .semibold), color: .labelColor, alignment: .left)
        let percentage = usage.map { "\($0.remainingPercent)% 剩余" } ?? "无数据"
        drawText(percentage, in: labelRect,
                 font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                 color: .secondaryLabelColor, alignment: .right)
        let barRect = NSRect(x: rect.minX, y: rect.minY + 17, width: rect.width, height: 8)
        Seg.draw(in: barRect, remaining: usage?.remainingPercent ?? 0, count: 16, gap: 2, hasData: usage != nil)
        if let usage {
            let reset = usage.resetLabel ?? usage.resetsAt.map { df.string(from: $0) }
            drawText(reset.map { "重置 " + $0 } ?? "重置未知",
                     in: NSRect(x: rect.minX, y: rect.minY + 27, width: rect.width, height: 15),
                     font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                     color: .secondaryLabelColor, alignment: .right)
        }
    }
}

// MARK: - Demo data (for screenshots / preview)

enum DemoData {
    static func claude() -> UsageSnapshot {
        var snap = UsageSnapshot()
        let cal = Calendar.current
        snap.fiveHour = UsageWindow(title: "5 小时", usedPercent: 55,
                                    resetsAt: cal.date(byAdding: .minute, value: 132, to: Date()))
        snap.weekly = UsageWindow(title: "周限额", usedPercent: 12,
                                  resetsAt: cal.date(byAdding: .hour, value: 96, to: Date()))
        return snap
    }

    static func codex() -> UsageSnapshot {
        var snap = UsageSnapshot()
        let cal = Calendar.current
        snap.fiveHour = UsageWindow(title: "5 小时", usedPercent: 8,
                                    resetsAt: cal.date(byAdding: .minute, value: 218, to: Date()))
        snap.weekly = UsageWindow(title: "周限额", usedPercent: 86,
                                  resetsAt: cal.date(byAdding: .hour, value: 51, to: Date()))
        return snap
    }

    static func gemini() -> UsageSnapshot {
        UsageSnapshot(fiveHour: UsageWindow(title: "5 小时", usedPercent: 26, resetsAt: nil, resetLabel: "17:30"),
                      weekly: UsageWindow(title: "周限额", usedPercent: 41, resetsAt: nil, resetLabel: "12月3日 09:15"))
    }

    static func providers() -> [ProviderUsage] {
        [ProviderUsage(label: "Claude Code", snapshot: claude()),
         ProviderUsage(label: "Codex", snapshot: codex()),
         ProviderUsage(label: "Gemini", snapshot: gemini())]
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

    /// Same layout as AppDelegate.statusSegment but drawn in explicit white so it
    /// reads on the dark preview strip (offscreen has no menu-bar auto-tinting).
    private func segment(_ label: String, window: (remaining: Int, tag: String)?) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let white = NSColor.white
        out.append(NSAttributedString(string: label + " ",
            attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: white]))
        guard let window else {
            out.append(NSAttributedString(string: "--",
                attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: white]))
            return out
        }
        out.append(NSAttributedString(string: window.tag + " ",
            attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: white]))
        if let base = NSImage(systemSymbolName: AppDelegate.batterySymbol(for: window.remaining),
                              accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            let img = base.withSymbolConfiguration(cfg) ?? base
            let tinted = NSImage(size: img.size, flipped: false) { rect in
                img.draw(in: rect)
                white.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            let att = NSTextAttachment()
            att.image = tinted
            att.bounds = CGRect(x: 0, y: -2.5, width: img.size.width, height: img.size.height)
            out.append(NSAttributedString(attachment: att))
        }
        out.append(NSAttributedString(string: " \(window.remaining)%",
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular),
                         .foregroundColor: white]))
        return out
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let title = NSMutableAttributedString()
        for (index, provider) in providers.enumerated() {
            if index > 0 {
                title.append(NSAttributedString(string: "   ", attributes: [.font: NSFont.systemFont(ofSize: 13)]))
            }
            let label = provider.label == "Claude Code" ? "Claude" : provider.label
            title.append(segment(label, window: provider.headline))
        }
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
        dropdown.providers = providers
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
    private var isRefreshing = false
    private var snapshot: UsageSnapshot?
    private var codexSnapshot: UsageSnapshot?
    private var geminiSnapshot: UsageSnapshot?
    private var claudeError: String?
    private var codexError: String?
    private let demo: Bool

    init(demo: Bool = false) {
        self.demo = demo
        super.init()
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        configureStatusItem()
        configureMenu()
        configureTouchBar()
        if demo {
            applyDemo()
        } else {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(geminiDidUpdate(_:)), name: GeminiBridge.notificationName, object: nil,
                suspensionBehavior: .coalesce)
            refresh()
            timer = Timer.scheduledTimer(withTimeInterval: Config.pollInterval, repeats: true) { [weak self] _ in
                self?.refresh()
            }
        }
    }

    private func applyDemo() {
        snapshot = DemoData.claude()
        codexSnapshot = DemoData.codex()
        geminiSnapshot = DemoData.gemini()
        updateUsagePresentation()
    }

    func applicationWillTerminate(_ note: Notification) {
        timer?.invalidate()
        codexClient.stop()
        DistributedNotificationCenter.default().removeObserver(self)
    }

    private func configureStatusItem() {
        guard statusItem.button != nil else { return }
        updateUsagePresentation()
    }

    private func configureMenu() {
        menu.delegate = self
        let usageItem = NSMenuItem()
        usageItem.view = menuUsageView
        menu.addItem(usageItem)
        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "立即刷新", action: #selector(refreshFromMenu), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let geminiSetupItem = NSMenuItem(title: "连接 Gemini（Chrome）…", action: #selector(setUpGemini), keyEquivalent: "")
        geminiSetupItem.target = self
        geminiSetupItem.isEnabled = !demo
        menu.addItem(geminiSetupItem)

        let geminiUsageItem = NSMenuItem(title: "打开 Gemini 用量页", action: #selector(openGeminiUsage), keyEquivalent: "")
        geminiUsageItem.target = self
        menu.addItem(geminiUsageItem)

        let touchBarItem = NSMenuItem(title: "显示 Touch Bar", action: #selector(showTouchBar), keyEquivalent: "t")
        touchBarItem.target = self
        menu.addItem(touchBarItem)

        let quitItem = NSMenuItem(title: "退出 AI Usage Bar", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshGemini()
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

    @objc private func setUpGemini() {
        let alert = NSAlert()
        let extensionFolder = Bundle.main.resourceURL?.appendingPathComponent("Gemini Chrome Extension", isDirectory: true)
        guard let extensionFolder, FileManager.default.fileExists(atPath: extensionFolder.path),
              let executable = Bundle.main.executableURL else {
            alert.messageText = "需要先打包 AI Usage Bar"
            alert.informativeText = "运行 scripts/build-app.sh，然后从 build 文件夹打开应用。"
            alert.runModal()
            return
        }
        do {
            try GeminiBridge.registerChromeHost(executable: executable)
            alert.messageText = "在 Chrome 中加载 Gemini 扩展"
            alert.informativeText = "打开 chrome://extensions，启用「开发者模式」，点击「加载已解压的扩展程序」，并选择 Gemini Chrome Extension 文件夹。然后在 Chrome 中打开已登录的 Gemini 用量页。"
            alert.addButton(withTitle: "显示扩展文件夹")
            alert.addButton(withTitle: "关闭")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([extensionFolder])
            }
        } catch {
            alert.messageText = "无法连接 Chrome"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func openGeminiUsage() {
        let workspace = NSWorkspace.shared
        if let chrome = workspace.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
            workspace.open([GeminiBridge.usageURL], withApplicationAt: chrome,
                           configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        } else {
            workspace.open(GeminiBridge.usageURL)
        }
    }

    @objc private func geminiDidUpdate(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.refreshGemini() }
    }

    private func refreshGemini() {
        guard !demo else { return }
        geminiSnapshot = GeminiBridge.readUsage()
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
        refreshGemini()
        guard !isRefreshing else { return }
        isRefreshing = true

        let group = DispatchGroup()

        group.enter()
        client.readUsage { [weak self] result in
            DispatchQueue.main.async {
                defer { group.leave() }
                guard let self else { return }
                switch result {
                case .success(let newSnapshot):
                    self.snapshot = newSnapshot
                    self.claudeError = nil
                case .failure(let error):
                    self.claudeError = error.localizedDescription
                }
                self.updateUsagePresentation()
            }
        }

        group.enter()
        codexClient.readUsage { [weak self] result in
            DispatchQueue.main.async {
                defer { group.leave() }
                guard let self else { return }
                switch result {
                case .success(let snap):
                    self.codexSnapshot = snap
                    self.codexError = nil
                case .failure(let error):
                    self.codexError = error.localizedDescription
                }
                self.updateUsagePresentation()
            }
        }

        group.notify(queue: .main) { [weak self] in self?.isRefreshing = false }
    }

    private func updateUsagePresentation() {
        let geminiIsStale = geminiSnapshot.map { Date().timeIntervalSince($0.fetchedAt) >= GeminiBridge.staleAfter } ?? false
        let providers = [
            ProviderUsage(label: "Claude Code", snapshot: snapshot,
                          status: claudeError.map { "读取失败：\($0)" } ?? "正在读取额度…"),
            ProviderUsage(label: "Codex", snapshot: codexSnapshot,
                          status: codexError.map { "读取失败：\($0)" } ?? "正在读取额度…"),
            ProviderUsage(label: "Gemini", snapshot: geminiSnapshot, status: "等待 Chrome 同步", stale: geminiIsStale)
        ]
        menuUsageView.providers = providers
        touchUsageView.providers = providers
        guard let button = statusItem.button else { return }

        let title = NSMutableAttributedString()
        for (index, provider) in providers.enumerated() {
            if index > 0 {
                title.append(NSAttributedString(string: "   ", attributes: [.font: NSFont.systemFont(ofSize: 12)]))
            }
            let label = provider.label == "Claude Code" ? "Claude" : provider.label
            title.append(statusSegment(label + (provider.stale ? "*" : ""), window: provider.headline))
        }
        button.image = nil
        button.imagePosition = .noImage
        button.attributedTitle = title
        button.toolTip = providers.map(tooltip).joined(separator: "\n")
    }

    /// One "Label tag [battery] NN%" chunk for the status bar. No explicit text
    /// color so the menu bar keeps adapting it to light/dark appearance.
    private func statusSegment(_ label: String, window: (remaining: Int, tag: String)?) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let textFont = NSFont.systemFont(ofSize: 12)
        out.append(NSAttributedString(string: label + " ", attributes: [.font: textFont]))
        if let window {
            out.append(NSAttributedString(
                string: window.tag + " ",
                attributes: [.font: NSFont.systemFont(ofSize: 10)]))
            if let base = NSImage(systemSymbolName: Self.batterySymbol(for: window.remaining), accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                let img = base.withSymbolConfiguration(cfg) ?? base
                img.isTemplate = true
                let att = NSTextAttachment()
                att.image = img
                att.bounds = CGRect(x: 0, y: -2.5, width: img.size.width, height: img.size.height)
                out.append(NSAttributedString(attachment: att))
            }
            out.append(NSAttributedString(
                string: " \(window.remaining)%",
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)]))
        } else {
            out.append(NSAttributedString(string: "--", attributes: [.font: textFont]))
        }
        return out
    }

    private func tooltip(_ provider: ProviderUsage) -> String {
        if let snap = provider.snapshot, provider.headline != nil {
            let five = snap.fiveHour?.remainingPercent.description.appending("%") ?? "--"
            let week = snap.weekly?.remainingPercent.description.appending("%") ?? "--"
            let stale = provider.stale ? "（缓存）" : ""
            return "\(provider.label)\(stale)：5 小时 \(five)，周 \(week)"
        }
        return "\(provider.label)：\(provider.status)"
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

if GeminiBridge.handleChromeInvocation(arguments: CommandLine.arguments) {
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
