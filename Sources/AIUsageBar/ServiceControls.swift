import AppKit

/// Both menus and the physical Touch Bar edit one selection.
@MainActor
final class ServiceControls: NSObject {
    private enum Command {
        case toggle(Provider), only(Provider), all, matchMenuBar
    }

    private let defaults: UserDefaults?
    private(set) var selection: ServiceSelection
    var onChange: ((_ newlyVisible: Set<Provider>) -> Void)?
    let menuBarItem = NSMenuItem(title: "Menu Bar Services", action: nil, keyEquivalent: "")
    let touchBarItem = NSMenuItem(title: "Touch Bar Services", action: nil, keyEquivalent: "")
    let picker = NSPopoverTouchBarItem(identifier: .init("com.local.aiusagebar.services"))
    private let segments = NSSegmentedControl(labels: Provider.allCases.map(\.shortLabel),
                                              trackingMode: .selectAny, target: nil, action: nil)
    private let matchButton = NSButton(title: "Match Menu Bar", target: nil, action: nil)

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        selection = ServiceSelection(defaults: defaults)
        super.init()
        configureMenu(menuBarItem, bar: .menuBar)
        configureMenu(touchBarItem, bar: .touchBar)
        configurePicker()
        updateControls()
    }

    private func configureMenu(_ parent: NSMenuItem, bar: ServiceSelection.Bar) {
        let menu = NSMenu(title: parent.title)
        menu.autoenablesItems = false
        parent.submenu = menu
        func add(_ title: String, _ command: Command) {
            let item = menu.addItem(withTitle: title, action: #selector(menuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = command
        }
        if bar == .touchBar {
            add("Match Menu Bar", .matchMenuBar)
            menu.addItem(.separator())
        }
        for provider in Provider.allCases {
            add(provider.label, .toggle(provider))
        }
        menu.addItem(.separator())
        for provider in Provider.allCases {
            add(provider.shortLabel + " Only", .only(provider))
        }
        add("Show All", .all)
    }

    private func configurePicker() {
        picker.collapsedRepresentationLabel = "Services"
        picker.customizationLabel = "Touch Bar Services"
        picker.showsCloseButton = true
        segments.target = self
        segments.action = #selector(selectSegments(_:))
        segments.setAccessibilityLabel("Touch Bar Services")
        for index in Provider.allCases.indices {
            segments.setWidth(88, forSegment: index)
        }
        let services = NSCustomTouchBarItem(identifier: .init("com.local.aiusagebar.choices"))
        services.view = segments

        matchButton.setButtonType(.pushOnPushOff)
        matchButton.target = self
        matchButton.action = #selector(toggleMatch)
        let match = NSCustomTouchBarItem(identifier: .init("com.local.aiusagebar.match"))
        match.view = matchButton
        picker.popoverTouchBar.templateItems = [services, match]
        picker.popoverTouchBar.defaultItemIdentifiers = [services.identifier, match.identifier]
    }

    private func updateControls() {
        for (parent, bar) in [(menuBarItem, ServiceSelection.Bar.menuBar), (touchBarItem, .touchBar)] {
            let selected = selection.services(on: bar)
            for item in parent.submenu?.items ?? [] {
                guard let command = item.representedObject as? Command else { continue }
                switch command {
                case .toggle(let provider):
                    let visible = selected.contains(provider)
                    item.state = visible ? .on : .off
                    item.isEnabled = !visible || selected.count > 1
                case .matchMenuBar:
                    item.state = selection.matchesMenuBar ? .on : .off
                case .only, .all:
                    break
                }
            }
        }
        for (index, provider) in Provider.allCases.enumerated() {
            segments.setSelected(selection.touchBar.contains(provider), forSegment: index)
        }
        matchButton.state = selection.matchesMenuBar ? .on : .off
    }

    private func edit(_ change: (inout ServiceSelection) -> Void) {
        let previous = selection
        change(&selection)
        // Restore the final selected segment if the user tried to clear it.
        updateControls()
        guard selection != previous else { return }
        if let defaults { selection.save(to: defaults) }
        onChange?(selection.active.subtracting(previous.active))
    }

    @objc private func menuAction(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? Command else { return }
        let bar: ServiceSelection.Bar = sender.menu === touchBarItem.submenu ? .touchBar : .menuBar
        edit { value in
            switch command {
            case .toggle(let provider):
                value.select(value.services(on: bar).symmetricDifference([provider]), on: bar)
            case .only(let provider):
                value.select([provider], on: bar)
            case .all:
                value.select(Set(Provider.allCases), on: bar)
            case .matchMenuBar:
                value.matchMenuBar(!value.matchesMenuBar)
            }
        }
    }

    @objc private func selectSegments(_ sender: NSSegmentedControl) {
        let selected = Provider.allCases.enumerated().compactMap { index, provider in
            sender.isSelected(forSegment: index) ? provider : nil
        }
        edit { $0.select(Set(selected), on: .touchBar) }
    }

    @objc private func toggleMatch() {
        edit { $0.matchMenuBar(!$0.matchesMenuBar) }
    }
}
