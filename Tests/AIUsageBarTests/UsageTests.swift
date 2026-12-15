import Foundation
import Testing
@testable import AIUsageBar

@Test func resetTimesStayInEnglishOnLocalizedPages() {
    #expect(UsageText.resetLabel("12月17日19:17") == "Dec 17, 19:17")
    #expect(UsageText.resetLabel("1月8日下午 3:17") == "Jan 8, 3:17 PM")
    #expect(UsageText.resetLabel("明天 13:15") == "Tomorrow 13:15")
    #expect(UsageText.resetLabel("3 小时 15 分钟后") == "3 h 15 m")
    #expect(UsageText.resetLabel("in 2h 30m") == "in 2h 30m")
    #expect(UsageText.resetLabel("未知时间") == nil)
}

@Test func spendingControlsAndCreditsAreSeparateFromIncludedUsage() throws {
    let budget: [String: Any] = ["limit": "25", "used": "5", "remainingPercent": 80]
    let snapshot = try QuotaParser.codex(["rateLimits": ["individualLimit": budget, "spendControlReached": true] as [String: Any]])
    #expect(snapshot.notice == "Spending limit reached")
    #expect(snapshot.windows.first?.remainingPercent == 80)
    let credits = try QuotaParser.codex(["rateLimits": ["credits": ["unlimited": true]]])
    #expect(credits.notice == "Unlimited credits")
    #expect(credits.headline == nil)
}

@Test func claudeSeparatesGlobalAndModelSpecificUsage() throws {
    let response = Data("""
        {"limits":{"seven_day_sonnet":{"utilization":100},"seven_day":{"utilization":1},
        "seven_day_opus":{"used_percent":0.5},"seven_day_fable":{"used_fraction":0.25},
        "five_hour":{"utilization":0,"resets_at":"2027-01-02T00:00:00.000Z"}}}
        """.utf8)
    let snapshot = try QuotaParser.claude(response)
    #expect(snapshot.windows.map(\.displayTitle) == ["5 hours", "Weekly", "Fable · Weekly", "Opus · Weekly", "Sonnet · Weekly"])
    #expect(snapshot.windows.map(\.usedPercent) == [0, 1, 25, 0.5, 100])
    #expect(snapshot.windows[1].remainingPercent == 99)
    #expect(snapshot.headline?.remainingPercent == 100)
    #expect(snapshot.headline?.resetsAt != nil)
}

@Test func codexWeeklyOnlyAndPerModelLimits() throws {
    let response: [String: Any] = [
        "rateLimitsByLimitId": [
            "codex": ["primary": ["usedPercent": 6, "windowDurationMins": 10080], "secondary": NSNull()],
            "model": ["limitName": "Model", "primary": ["usedPercent": 20, "windowDurationMins": 1440]],
            "unused": NSNull()
        ] as [String: Any]
    ]
    let snapshot = try QuotaParser.codex(response)
    #expect(snapshot.headline?.tag == "7d")
    #expect(snapshot.windows.map(\.displayTitle) == ["Weekly", "Model · Daily"])
    #expect(snapshot.windows.map(\.remainingPercent) == [94, 80])
}

@Test func codexHandlesReversedAndUnspecifiedPeriods() throws {
    let snapshot = try QuotaParser.codex(["rateLimits": [
        "primary": ["usedPercent": 100, "windowDurationMins": 10080],
        "secondary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1800000000000]
    ]])
    #expect(snapshot.windows.map(\.tag) == ["5h", "7d"])
    #expect(snapshot.headline?.tag == "7d")
    #expect(snapshot.windows[0].resetsAt?.timeIntervalSince1970 == 1800000000)
    let unknown = try QuotaParser.codex(["rateLimits": ["primary": ["usedPercent": 67]]])
    #expect(unknown.headline?.title == "Primary")
    let restricted = try QuotaParser.codex(["ordinaryUsageAllowed": false, "rateLimits": [:]] as [String: Any])
    #expect(restricted.notice != nil)
    #expect(restricted.headline == nil)
}

@Test func invalidResponsesDoNotBecomeUnusedQuotas() {
    for payload in ["{}", #"{"five_hour":{"utilization":true}}"#, #"{"seven_day":{"utilization":"nan"}}"#] {
        #expect(throws: QuotaError.self) { try QuotaParser.claude(Data(payload.utf8)) }
    }
    #expect(throws: QuotaError.self) {
        try QuotaParser.codex(["rateLimits": ["primary": ["usedPercent": 120]]])
    }
}

@Test func webFallbackAndExpiry() {
    let now = Date()
    let row = UsageWindow(title: "Weekly", usedPercent: 10)
    let local = UsageSnapshot(windows: [row], fetchedAt: now, source: "Codex")
    let web = UsageSnapshot(windows: [row], fetchedAt: now, source: "Chrome")
    let normal = ProviderUsage.resolve(.codex, local: local, error: nil, web: web, now: now)
    #expect(normal.snapshot?.source == "Codex")
    let fallback = ProviderUsage.resolve(.codex, local: local, error: "Offline", web: web, now: now)
    #expect(fallback.snapshot?.source == "Chrome")
    let stale = ProviderUsage.resolve(.gemini, local: nil, error: nil, web: web, now: now.addingTimeInterval(480))
    #expect(stale.stale && stale.headline == nil)
    let expired = ProviderUsage.resolve(.gemini, local: nil, error: nil, web: web, now: now.addingTimeInterval(86400))
    #expect(expired.snapshot == nil)
}
