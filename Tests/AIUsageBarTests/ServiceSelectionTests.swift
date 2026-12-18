import Foundation
import Testing
@testable import AIUsageBar

private func withPreferences(_ body: (UserDefaults) throws -> Void) throws {
    let suite = "AIUsageBarTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try body(defaults)
}

@Test func touchBarFollowsMenuUntilCustomized() {
    var selection = ServiceSelection()
    #expect(selection.menuBar == Set(Provider.allCases))
    #expect(selection.touchBar == selection.menuBar)
    #expect(selection.matchesMenuBar)

    selection.select([.codex, .gemini], on: .touchBar)
    #expect(selection.menuBar.count == 3)
    #expect(!selection.matchesMenuBar)
    selection.select([.codex], on: .touchBar)
    selection.select([.gemini], on: .menuBar)
    #expect(selection.touchBar == [.codex])
    #expect(selection.active == [.codex, .gemini])

    selection.matchMenuBar(true)
    #expect(selection.active == [.gemini])
    selection.select([.claude, .codex], on: .menuBar)
    #expect(selection.touchBar == [.claude, .codex])
    selection.matchMenuBar(false)
    selection.select([.gemini], on: .menuBar)
    #expect(selection.touchBar == [.claude, .codex])
}

@Test func preserveLegacySettingsAndRecoverFromInvalidValues() throws {
    try withPreferences { defaults in
        defaults.set(["claude", "unknown", "claude"], forKey: "hiddenProviders")
        var selection = ServiceSelection(defaults: defaults)
        #expect(selection.menuBar == [.codex, .gemini])
        #expect(selection.matchesMenuBar)
        #expect(selection.touchBar == selection.menuBar)
        selection.select([.codex], on: .touchBar)
        selection.save(to: defaults)
        #expect(ServiceSelection(defaults: defaults) == selection)
        selection.matchMenuBar(true)
        selection.save(to: defaults)
        #expect(defaults.object(forKey: "touchBarProviders") == nil)
        #expect(ServiceSelection(defaults: defaults) == selection)
        defaults.set(Provider.allCases.map(\.rawValue), forKey: "hiddenProviders")
        defaults.set(["unknown"], forKey: "touchBarProviders")
        #expect(ServiceSelection(defaults: defaults) == ServiceSelection())
    }
}

@Test func everyPairOfSelectionsSurvivesReloadInDisplayOrder() throws {
    let services = Provider.allCases
    let readings = services.map { ProviderUsage(provider: $0, snapshot: nil) }
    let choices = (1..<(1 << services.count)).map { mask in
        services.indices.filter { mask & (1 << $0) != 0 }.map { services[$0] }
    }
    try withPreferences { defaults in
        for menu in choices {
            for touch in choices {
                var selection = ServiceSelection()
                selection.select(Set(menu), on: .menuBar)
                selection.select(Set(touch), on: .touchBar)
                selection.save(to: defaults)
                let restored = ServiceSelection(defaults: defaults)
                #expect(restored == selection)
                #expect(!restored.matchesMenuBar)
                #expect(restored.visible(readings, on: .menuBar).map(\.provider) == menu)
                #expect(restored.visible(readings, on: .touchBar).map(\.provider) == touch)
                #expect(restored.active == Set(menu + touch))
            }
        }
    }
}

@Test func neitherBarCanBeEmpty() {
    var selection = ServiceSelection()
    selection.select([.codex], on: .menuBar)
    selection.select([], on: .touchBar)
    #expect(selection.matchesMenuBar)
    selection.select([.gemini], on: .touchBar)
    selection.select([], on: .menuBar)
    selection.select([], on: .touchBar)
    #expect(selection.touchBar == [.gemini])
    #expect(selection.menuBar == [.codex])
}
