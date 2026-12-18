import AppKit
import Testing
@testable import AIUsageBar

@MainActor
@Test func nativeMenusAndTouchBarStayInSync() throws {
    _ = NSApplication.shared
    let suite = "AIUsageBarTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let controls = ServiceControls(defaults: defaults)
    var changes: [Set<Provider>] = []
    controls.onChange = { changes.append($0) }
    let menu = try #require(controls.menuBarItem.submenu)
    let touch = try #require(controls.touchBarItem.submenu)
    let picker = controls.picker.popoverTouchBar
    let views = picker.itemIdentifiers.compactMap { picker.item(forIdentifier: $0)?.view }
    let segments = try #require(views.compactMap { $0 as? NSSegmentedControl }.first)
    let match = try #require(views.compactMap { $0 as? NSButton }.first)

    func choose(_ title: String, in menu: NSMenu) throws {
        let item = try #require(menu.item(withTitle: title))
        try #require(item.isEnabled)
        menu.performActionForItem(at: menu.index(of: item))
    }

    #expect(segments.segmentCount == 3)
    #expect(match.state == .on)
    #expect(touch.item(withTitle: "Claude")?.state == .on)
    try choose("Claude", in: touch)
    #expect(controls.selection.touchBar == [.codex, .gemini])
    #expect(menu.item(withTitle: "Claude")?.state == .on)
    #expect(!segments.isSelected(forSegment: 0))
    #expect(match.state == .off)
    try choose("GPT Only", in: touch)
    #expect(controls.selection.touchBar == [.codex])
    #expect(touch.item(withTitle: "GPT / Codex")?.isEnabled == false)
    #expect(changes == [[], []])

    // An attempt to clear the last segment restores its checkmark.
    segments.setSelected(false, forSegment: 1)
    _ = segments.sendAction(segments.action, to: segments.target)
    #expect(segments.isSelected(forSegment: 1))
    #expect(changes.count == 2)
    try choose("Gemini Only", in: menu)
    #expect(controls.selection.active == [.codex, .gemini])
    segments.setSelected(true, forSegment: 0)
    _ = segments.sendAction(segments.action, to: segments.target)
    #expect(touch.item(withTitle: "Claude")?.state == .on)
    #expect(changes.last == [.claude])
    #expect(ServiceControls(defaults: defaults).selection == controls.selection)

    match.performClick(nil)
    #expect(controls.selection.matchesMenuBar)
    #expect(controls.selection.touchBar == [.gemini])
    #expect(touch.item(withTitle: "Match Menu Bar")?.state == .on)
    try choose("Show All", in: menu)
    #expect(changes.last == [.claude, .codex])
    try choose("GPT Only", in: menu)
    #expect(controls.selection.touchBar == [.codex])
    try choose("Show All", in: touch)
    #expect(controls.selection.touchBar == Set(Provider.allCases))
    #expect(controls.selection.menuBar == [.codex])
    try choose("Match Menu Bar", in: touch)
    #expect(ServiceControls(defaults: defaults).selection.touchBar == [.codex])
}
