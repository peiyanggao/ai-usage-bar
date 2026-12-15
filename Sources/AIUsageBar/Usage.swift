import Foundation

enum UsageText {
    static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d, HH:mm"
        return formatter
    }()

    static func containsHan(_ text: String) -> Bool {
        text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
    }

    // Web labels are localized, including those saved by the original extension.
    // Keep reset times in the site's timezone, without inferring a year or offset.
    static func resetLabel(_ raw: String?) -> String? {
        guard var label = raw?.precomposedStringWithCompatibilityMapping else { return nil }
        guard containsHan(label) else { return label }
        if let date = label.firstMatch(of: #/(\d{1,2})\s*月\s*(\d{1,2})\s*[日号號]/#),
           let month = Int(date.1), (1...12).contains(month),
           let day = Int(date.2), (1...31).contains(day) {
            let monthName = timestamp.shortMonthSymbols[month - 1]
            label.replaceSubrange(date.range, with: "\(monthName) \(day), ")
        }
        for (original, english) in [("今天", "Today "), ("明天", "Tomorrow "),
                                    ("上午", "AM "), ("下午", "PM "), ("晚上", "PM "),
                                    ("凌晨", "AM "), ("中午", "PM "),
                                    ("小时", "h "), ("小時", "h "), ("分钟", "m "), ("分鐘", "m "),
                                    ("天", "d "), ("后", ""), ("後", "")] {
            label = label.replacingOccurrences(of: original, with: english)
        }
        label = label.replacingOccurrences(of: #"(AM|PM)\s*(\d{1,2}:\d{2})"#, with: "$2 $1", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        return label.isEmpty || containsHan(label) ? nil : label
    }
}

struct UsageWindow {
    var title: String
    var usedPercent: Double
    var resetsAt: Date? = nil
    var resetLabel: String? = nil
    var scope: String? = nil

    var remainingPercent: Int { Int((100 - usedPercent).rounded()) }
    var remainingText: String {
        if remainingPercent == 0 && usedPercent < 100 { return "<1%" }
        if remainingPercent == 100 && usedPercent > 0 { return ">99%" }
        return "\(remainingPercent)%"
    }
    var displayTitle: String { scope.map { "\($0) · \(title)" } ?? title }

    var tag: String {
        switch title {
        case "5 hours": return "5h"
        case "Weekly": return "7d"
        case "Daily": return "1d"
        case "Monthly": return "1mo"
        default: return title.replacingOccurrences(of: " hours", with: "h")
            .replacingOccurrences(of: " hour", with: "h")
            .replacingOccurrences(of: " days", with: "d")
            .replacingOccurrences(of: " min", with: "m")
        }
    }
}

struct UsageSnapshot {
    var windows: [UsageWindow]
    var fetchedAt = Date()
    var source: String
    var notice: String? = nil

    // Prefer the normal allowance. A depleted shared window takes precedence
    // over a shorter window that still has capacity.
    var headline: UsageWindow? {
        windows.first { $0.scope == nil && $0.usedPercent >= 100 } ?? windows.first
    }
}

enum Provider: String, CaseIterable, Codable {
    case claude, codex, gemini

    var label: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "GPT / Codex"
        case .gemini: return "Gemini"
        }
    }

    var shortLabel: String { self == .codex ? "GPT" : label }

    var usageURL: URL {
        switch self {
        case .claude: return URL(string: "https://claude.ai/settings/usage")!
        case .codex: return URL(string: "https://chatgpt.com/codex/settings/usage")!
        case .gemini: return URL(string: "https://gemini.google.com/usage")!
        }
    }
}

struct ProviderUsage {
    static let freshFor: TimeInterval = 8 * 60
    static let retainFor: TimeInterval = 24 * 60 * 60
    let provider: Provider
    let snapshot: UsageSnapshot?
    var status = "Loading usage…"
    var stale = false

    var headline: UsageWindow? {
        guard let window = snapshot?.headline, !stale else { return nil }
        return window
    }

    static func resolve(_ provider: Provider, local: UsageSnapshot?, error: String?,
                        web: UsageSnapshot?, now: Date = Date()) -> ProviderUsage {
        for sample in [error == nil ? local : nil, web].compactMap({ $0 }) {
            let age = now.timeIntervalSince(sample.fetchedAt)
            guard age >= -60 && age < freshFor else { continue }
            var current = sample
            current.windows.removeAll { ($0.resetsAt ?? .distantFuture) <= now }
            if !current.windows.isEmpty || current.notice != nil {
                return ProviderUsage(provider: provider, snapshot: current)
            }
        }
        let recent = [local, web].compactMap { $0 }
            .filter { (0..<retainFor).contains(now.timeIntervalSince($0.fetchedAt)) }
            .max { $0.fetchedAt < $1.fetchedAt }
        let message: String
        if let error {
            message = error
        } else if web != nil {
            message = "Usage is out of date. Reload the usage page in Chrome."
        } else if local != nil {
            message = "Waiting for fresh usage data"
        } else if provider == .gemini {
            message = "Connect the Chrome extension and open the Gemini usage page."
        } else {
            message = "Loading usage…"
        }
        return ProviderUsage(provider: provider, snapshot: recent, status: message, stale: recent != nil)
    }
}

enum QuotaError: LocalizedError {
    case missing, invalid

    var errorDescription: String? {
        switch self {
        case .missing: return "No limits reported for this account"
        case .invalid: return "Unrecognized usage format"
        }
    }
}

enum QuotaParser {
    typealias Object = [String: Any]

    private static func number(_ value: Any?) -> Double? {
        let result: Double?
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            result = n.doubleValue
        } else if let s = value as? String {
            result = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            return nil
        }
        guard let result, result.isFinite else { return nil }
        return result
    }

    private static func percentage(_ obj: Object) -> Double? {
        for key in ["utilization", "usedPercent", "used_percent", "used_percentage", "percent_used",
                    "percent", "remainingPercent", "remaining_percent", "remaining_percentage",
                    "used_fraction", "remaining_fraction", "used"] {
            guard var value = number(obj[key]) else { continue }
            // Percentage fields use 0…100, including 1% and fractional percentages.
            if key.hasSuffix("_fraction") || (key == "used" && value > 0 && value < 1) {
                value *= 100
            }
            guard (0...100).contains(value) else { return nil }
            return key.hasPrefix("remaining") ? 100 - value : value
        }
        return nil
    }

    private static func reset(_ obj: Object) -> Date? {
        for key in ["resets_at", "resetsAt", "reset_at", "resetAt", "reset", "resets"] {
            if let timestamp = number(obj[key]), timestamp > 0, timestamp < 1e14 {
                return Date(timeIntervalSince1970: timestamp > 1e12 ? timestamp / 1000 : timestamp)
            }
            if let text = obj[key] as? String {
                let iso = ISO8601DateFormatter()
                if let date = iso.date(from: text) { return date }
                iso.formatOptions.insert(.withFractionalSeconds)
                if let date = iso.date(from: text) { return date }
            }
        }
        return nil
    }

    static func claude(_ data: Data) throws -> UsageSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object else { throw QuotaError.invalid }
        let periods: [(String, [String])] = [
            ("5 hours", ["five_hour", "five_hours", "fivehour", "5h", "5_hour", "session", "current_session"]),
            ("Daily", ["daily", "one_day", "24h"]),
            ("Weekly", ["seven_day", "seven_days", "sevenday", "7d", "7_day", "weekly", "week"]),
            ("Monthly", ["monthly", "month", "thirty_day"])
        ]
        var windows: [UsageWindow] = []
        func collect(_ dict: Object, depth: Int) {
            for key in dict.keys.sorted() {
                guard let obj = dict[key] as? Object else { continue }
                let normalized = key.lowercased().replacingOccurrences(of: "-", with: "_")
                if let used = percentage(obj) {
                    for (title, aliases) in periods {
                        guard let prefix = aliases.first(where: { normalized == $0 || normalized.hasPrefix($0 + "_") }) else { continue }
                        let suffix = normalized.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
                        let scope = ["", "all", "all_models"].contains(suffix) ? nil :
                            suffix.replacingOccurrences(of: "_", with: " ").capitalized
                        let name = scope.map { UsageText.containsHan($0) ? "Model" : $0 }
                        windows.append(UsageWindow(title: title, usedPercent: used, resetsAt: reset(obj), scope: name))
                        break
                    }
                } else if depth < 2 {
                    collect(obj, depth: depth + 1)
                }
            }
        }
        collect(root, depth: 0)
        let ordered = periods.flatMap { period in windows.filter { $0.title == period.0 } }
        var result = ordered.filter { $0.scope == nil } + ordered.filter { $0.scope != nil }
        if let extra = root["extra_usage"] as? Object, extra["is_enabled"] as? Bool == true,
           let used = percentage(extra) {
            result.append(UsageWindow(title: "Monthly", usedPercent: used, resetsAt: reset(extra), scope: "Extra usage"))
        }
        guard !result.isEmpty else { throw QuotaError.missing }
        return UsageSnapshot(windows: result, source: "Claude Code")
    }

    private static func duration(_ obj: Object) -> Int? {
        let minutes = number(obj["windowDurationMins"] ?? obj["window_duration_mins"])
            ?? number(obj["limit_window_seconds"]).map { $0 / 60 }
            ?? number(obj["window_minutes"])
        guard let minutes, (1...5256000).contains(minutes), minutes.rounded() == minutes else { return nil }
        return Int(minutes)
    }

    private static func periodTitle(_ minutes: Int) -> String {
        switch minutes {
        case 60: return "1 hour"
        case 1440: return "Daily"
        case 10080: return "Weekly"
        case 43200: return "30 days"
        case _ where minutes % 1440 == 0: return "\(minutes / 1440) days"
        case _ where minutes % 60 == 0: return "\(minutes / 60) hours"
        default: return "\(minutes) min"
        }
    }

    private static func codexWindows(_ limit: Object, scope: String?) -> [UsageWindow] {
        let rows = ["primary", "secondary"].compactMap { key -> (Int?, UsageWindow)? in
            guard let obj = (limit[key] ?? limit[key + "_window"]) as? Object,
                  let used = percentage(obj) else { return nil }
            let minutes = duration(obj)
            let label = minutes.map(periodTitle) ?? (key == "primary" ? "Primary" : "Secondary")
            return (minutes, UsageWindow(title: label, usedPercent: used, resetsAt: reset(obj), scope: scope))
        }
        return rows.sorted { ($0.0 ?? .max) < ($1.0 ?? .max) }.map(\.1)
    }

    static func codex(_ result: Any) throws -> UsageSnapshot {
        guard let root = result as? Object else { throw QuotaError.invalid }
        let rawBuckets = (root["rateLimitsByLimitId"] ?? root["rate_limits_by_limit_id"]) as? Object ?? [:]
        let buckets = rawBuckets.compactMapValues { $0 as? Object }
        let legacy = (root["rateLimits"] ?? root["rate_limits"] ?? root["rate_limit"]) as? Object
        let mainKey = ["codex", "chatgpt", "default"].first { buckets[$0] != nil }
        let main = mainKey.flatMap { buckets[$0] } ?? legacy ?? [:]
        var windows = codexWindows(main, scope: nil)
        if windows.isEmpty, let legacy {
            windows = codexWindows(legacy, scope: nil)
        }
        let mainID = (main["limitId"] ?? main["limit_id"]) as? String
        for key in buckets.keys.sorted() where key != mainKey && key != mainID {
            guard let limit = buckets[key] else { continue }
            let name = (limit["limitName"] ?? limit["limit_name"]) as? String
            let scope = name.flatMap { $0.isEmpty ? nil : $0 } ?? key
            windows += codexWindows(limit, scope: UsageText.containsHan(scope) ? "Model" : scope)
        }
        if let budget = main["individualLimit"] as? Object,
           let cap = budget["limit"] as? String, cap != "unlimited", let used = percentage(budget) {
            windows.append(UsageWindow(title: "Spending", usedPercent: used, resetsAt: reset(budget), scope: "Personal"))
        }
        let credits = main["credits"] as? Object
        let notice: String?
        if main["spendControlReached"] as? Bool == true {
            notice = "Spending limit reached"
        } else if (main["rateLimitReachedType"] as? String)?.contains("credits_depleted") == true {
            notice = "Workspace credits depleted"
        } else if root["ordinaryUsageAllowed"] as? Bool == false || main["rateLimitReachedType"] is String {
            notice = "Usage restricted"
        } else if windows.isEmpty, credits?["unlimited"] as? Bool == true {
            notice = "Unlimited credits"
        } else if windows.isEmpty, let balance = credits?["balance"] as? String, number(balance) != nil {
            notice = "Credits available · " + balance
        } else {
            notice = nil
        }
        guard !windows.isEmpty || notice != nil else { throw QuotaError.missing }
        return UsageSnapshot(windows: windows, source: "Codex", notice: notice)
    }
}
