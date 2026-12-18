import Foundation

/// The menu bar owns the original v0.3 preference. A missing Touch Bar
/// preference means that the two bars follow the same selection.
struct ServiceSelection: Equatable {
    enum Bar { case menuBar, touchBar }

    private(set) var menuBar: Set<Provider>
    private var customTouchBar: Set<Provider>?
    var touchBar: Set<Provider> { customTouchBar ?? menuBar }
    var matchesMenuBar: Bool { customTouchBar == nil }
    var active: Set<Provider> { menuBar.union(touchBar) }

    init(defaults: UserDefaults? = nil) {
        func read(_ key: String) -> Set<Provider> {
            Set((defaults?.stringArray(forKey: key) ?? []).compactMap(Provider.init(rawValue:)))
        }
        let all = Set(Provider.allCases)
        let visible = all.subtracting(read("hiddenProviders"))
        menuBar = visible.isEmpty ? all : visible
        let custom = read("touchBarProviders")
        customTouchBar = custom.isEmpty ? nil : custom
    }

    func save(to defaults: UserDefaults) {
        let hidden = Provider.allCases.filter { !menuBar.contains($0) }
        defaults.set(hidden.map(\.rawValue), forKey: "hiddenProviders")
        if let customTouchBar {
            let visible = Provider.allCases.filter { customTouchBar.contains($0) }
            defaults.set(visible.map(\.rawValue), forKey: "touchBarProviders")
        } else {
            defaults.removeObject(forKey: "touchBarProviders")
        }
    }

    func services(on bar: Bar) -> Set<Provider> {
        bar == .menuBar ? menuBar : touchBar
    }

    func visible(_ readings: [ProviderUsage], on bar: Bar) -> [ProviderUsage] {
        let selected = services(on: bar)
        return readings.filter { selected.contains($0.provider) }
    }

    mutating func select(_ providers: Set<Provider>, on bar: Bar) {
        guard !providers.isEmpty else { return }
        switch bar {
        case .menuBar: menuBar = providers
        case .touchBar: customTouchBar = providers
        }
    }

    mutating func matchMenuBar(_ enabled: Bool) {
        customTouchBar = enabled ? nil : touchBar
    }
}
