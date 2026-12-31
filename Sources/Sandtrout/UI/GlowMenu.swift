import AppKit
import Combine
import SwiftUI

/// A floating glass menu drawn from an ordinary NSMenu. The NSMenu stays the truth: titles, states,
/// enabled checks, shortcuts, submenus and actions are read from it and run through it, so nothing
/// has to be written twice. A menu it can't show in full opens as the native one.
///
/// Its panels never become key. The view that had the keyboard keeps it, so actions sent to the
/// first responder still find it, and panels that close on losing the keyboard (Quick Ask) stay.
@MainActor
final class GlowMenu {
    private static var current: GlowMenu?

    /// Opens `menu` with its top left corner at `point`, in `view`'s coordinates. Returns at once.
    static func show(_ menu: NSMenu, from view: NSView, at point: NSPoint) {
        current?.close()
        prepare(menu)
        // VoiceOver follows the keyboard's focus, which these panels never take.
        guard let window = view.window, canCopy(menu), !NSWorkspace.shared.isVoiceOverEnabled else {
            menu.popUp(positioning: nil, at: point, in: view)
            return
        }
        let corner = window.convertPoint(toScreen: view.convert(point, to: nil))
        let shown = GlowMenu()
        current = shown
        shown.open(menu, at: corner, over: window)
    }

    // MARK: - Reading the NSMenu

    /// Fills menus that are made when they open, and runs their enabled checks, submenus included:
    /// typing finds items in those too.
    private static func prepare(_ menu: NSMenu) {
        menu.delegate?.menuNeedsUpdate?(menu)
        validate(menu)
    }

    private static func validate(_ menu: NSMenu) {
        menu.update()
        for item in menu.items where !item.isHidden {
            if let submenu = item.submenu, submenu !== NSApp.servicesMenu { prepare(submenu) }
        }
    }

    /// Only what these panels can show and run as it is. The rest stays native.
    static func canCopy(_ menu: NSMenu) -> Bool {
        if menu === NSApp.servicesMenu || menu.presentationStyle != .regular { return false }
        if let delegate = menu.delegate, delegate.responds(to: #selector(NSMenuDelegate.numberOfItems(in:))) { return false }
        return menu.items.allSatisfy { item in
            guard item.view == nil, !item.isAlternate, item.attributedTitle == nil else { return false }
            return item.submenu.map(canCopy) ?? true
        }
    }

    // MARK: - Levels

    /// The menu, then each open submenu.
    private var levels: [GlowMenuLevel] = []
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    /// Opens or closes submenus once the pointer rests, so it can cross other rows on its way.
    private var settling: Task<Void, Never>?
    private var isRefreshing = false
    /// A press that began in the menu, or was dragged into it, runs the row it ends on.
    private var isPressed = false
    /// Where the pointer was at the start. The hand shakes during the click that opens a menu, and
    /// that must not run the row that happens to be under it.
    private let start = NSEvent.mouseLocation

    private func open(_ menu: NSMenu, at corner: NSPoint, over window: NSWindow) {
        push(menu, at: corner, beside: nil)
        watchEvents()
        watchChanges()
        watchEndings(of: window)
    }

    private func push(_ menu: NSMenu, at corner: NSPoint, beside row: NSRect?) {
        menu.delegate?.menuWillOpen?(menu)
        let level = GlowMenuLevel(menu: menu, corner: corner, beside: row)
        level.list.onPointer = { [weak self, weak level] target in
            guard let self, let level else { return }
            self.pointerMoved(to: target, in: level)
        }
        level.list.onPress = { [weak self, weak level] target in
            guard let self, let level else { return }
            self.choose(target, in: level)
        }
        levels.append(level)
        level.show()
    }

    /// Closes the submenus after the first `count` levels.
    private func trim(to count: Int) {
        while levels.count > count {
            let level = levels.removeLast()
            level.panel.orderOut(nil)
            level.menu.delegate?.menuDidClose?(level.menu)
        }
    }

    private func close() {
        settling?.cancel()
        monitors.forEach { NSEvent.removeMonitor($0) }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        (monitors, observers) = ([], [])
        trim(to: 0)
        if Self.current === self { Self.current = nil }
    }

    private func openSubmenu(of target: GlowMenuTarget, in level: GlowMenuLevel, highlightFirst: Bool) {
        guard let index = levels.firstIndex(where: { $0 === level }), let row = level.layout.row(target),
              row.isEnabled, let submenu = row.item?.submenu else { return }
        if levels.indices.contains(index + 1), levels[index + 1].menu === submenu {
            if highlightFirst { levels[index + 1].moveToFirst() }
            return
        }
        trim(to: index + 1)
        let frame = level.screenFrame(of: row)
        push(submenu, at: NSPoint(x: frame.maxX, y: frame.maxY), beside: frame)
        if highlightFirst { levels.last?.moveToFirst() }
    }

    /// The menu is closed first: an action may open an alert, which must not find it still up.
    private func choose(_ target: GlowMenuTarget, in level: GlowMenuLevel) {
        guard let row = level.layout.row(target), row.isEnabled, let item = row.item else { return }
        if item.submenu != nil {
            openSubmenu(of: target, in: level, highlightFirst: false)
        } else {
            run(item)
        }
    }

    private func run(_ item: NSMenuItem) {
        // Held here: closing lets go of the menu, and an item without its menu runs nothing.
        let menu = item.menu
        close()
        guard let menu else { return NSSound.beep() }
        GlowMenuUses.count(item)
        menu.performActionForItem(at: menu.index(of: item))
    }

    // MARK: - The pointer

    private func pointerMoved(to target: GlowMenuTarget?, in level: GlowMenuLevel) {
        guard let index = levels.firstIndex(where: { $0 === level }) else { return }
        settling?.cancel()
        // The row a submenu came from stays lit while the pointer is in that submenu.
        for deeper in 0..<index { levels[deeper].highlight(levels[deeper].target(for: levels[deeper + 1].menu)) }
        guard let target else {
            if levels.count == index + 1 { level.highlight(nil) }
            return
        }
        level.highlight(target)
        settling = Task { [weak self, weak level] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self, let level else { return }
            self.settle(on: target, in: level)
        }
    }

    private func settle(on target: GlowMenuTarget, in level: GlowMenuLevel) {
        guard let index = levels.firstIndex(where: { $0 === level }) else { return }
        if level.layout.row(target)?.item?.submenu != nil {
            openSubmenu(of: target, in: level, highlightFirst: false)
        } else {
            trim(to: index + 1)
        }
    }

    private func level(at point: NSPoint) -> GlowMenuLevel? { levels.last { $0.panel.frame.contains(point) } }

    // MARK: - Events

    private func watchEvents() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let rest: NSEvent.EventTypeMask = [.keyDown, .scrollWheel, .leftMouseDragged, .rightMouseDragged, .leftMouseUp, .rightMouseUp]
        let local = NSEvent.addLocalMonitorForEvents(matching: clicks.union(rest)) { [weak self] event in
            // An NSEvent can't cross into the closure's result, so only the answer does.
            let passes = MainActor.assumeIsolated { self?.takes(event) != true }
            return passes ? event : nil
        }
        let elsewhere = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        monitors = [local, elsewhere].compactMap { $0 }
    }

    /// True when the menu used the event up.
    private func takes(_ event: NSEvent) -> Bool {
        let level = self.level(at: NSEvent.mouseLocation)
        switch event.type {
        case .keyDown:
            pressed(event)
            return true
        case .scrollWheel:
            return level == nil
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            isPressed = level != nil
            if level != nil { return true }
            close()
            // A left click only puts the menu away; a right click may open the next one.
            return event.type == .leftMouseDown
        case .leftMouseDragged, .rightMouseDragged:
            guard let level else { return false }
            let now = NSEvent.mouseLocation
            if hypot(now.x - start.x, now.y - start.y) > Space.s { isPressed = true }
            pointerMoved(to: level.target(at: NSEvent.mouseLocation), in: level)
            return true
        default:
            return released(over: level)
        }
    }

    private func released(over level: GlowMenuLevel?) -> Bool {
        defer { isPressed = false }
        guard isPressed, let level else { return level != nil }
        if let target = level.target(at: NSEvent.mouseLocation) { choose(target, in: level) }
        return true
    }

    // MARK: - The keyboard

    private func pressed(_ event: NSEvent) {
        settling?.cancel()
        // The deepest level someone moved into; a submenu that only opened by hovering waits.
        guard let index = levels.lastIndex(where: { $0.highlighted != nil }) ?? levels.indices.first else { return }
        let level = levels[index]
        if !event.modifierFlags.isDisjoint(with: [.command, .control]) { return runShortcut(event) }
        switch event.specialKey {
        case .downArrow?: step(level, 1)
        case .upArrow?: step(level, -1)
        case .tab?: step(level, 1)
        case .backTab?: step(level, -1)
        case .home?, .pageUp?: level.moveToFirst()
        case .end?, .pageDown?: level.moveToLast()
        case .rightArrow?: right(level)
        case .leftArrow?: left(level, index)
        case .carriageReturn?, .enter?, .newline?: activate(level)
        case .delete?, .backspace?, .deleteForward?: find(String(level.query.dropLast()), in: level, index)
        default: typed(event, level, index)
        }
    }

    private func typed(_ event: NSEvent, _ level: GlowMenuLevel, _ index: Int) {
        guard let text = event.characters, !text.isEmpty else { return }
        if text == "\u{1b}" {
            if level.query.isEmpty { close() } else { find("", in: level, index) }
        } else if text == " ", level.query.isEmpty {
            activate(level)
        } else if text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) }) {
            find(level.query + text, in: level, index)
        }
    }

    private func step(_ level: GlowMenuLevel, _ by: Int) {
        if let index = levels.firstIndex(where: { $0 === level }) { trim(to: index + 1) }
        level.step(by)
    }

    private func right(_ level: GlowMenuLevel) {
        guard let target = level.highlighted else { return level.moveToFirst() }
        if case .quick = target { return level.stepQuick(1) }
        openSubmenu(of: target, in: level, highlightFirst: true)
    }

    private func left(_ level: GlowMenuLevel, _ index: Int) {
        if case .quick? = level.highlighted { return level.stepQuick(-1) }
        if index > 0 { trim(to: index) }
    }

    private func activate(_ level: GlowMenuLevel) {
        guard let target = level.highlighted, let row = level.layout.row(target) else { return }
        if row.item?.submenu != nil { openSubmenu(of: target, in: level, highlightFirst: true) } else { choose(target, in: level) }
    }

    private func find(_ query: String, in level: GlowMenuLevel, _ index: Int) {
        guard query != level.query else { return }
        trim(to: index + 1)
        level.find(query)
    }

    /// A shortcut shown in the menu works while it is open, as in a native one.
    private func runShortcut(_ event: NSEvent) {
        guard let root = levels.first?.menu else { return }
        if let item = GlowMenuShortcut.item(for: event, in: root) { run(item) }
    }

    // MARK: - Changes while open

    private func watchChanges() {
        let center = NotificationCenter.default
        let changes = [NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification, NSMenu.didChangeItemNotification]
        observers = changes.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let changed = (note.object as? NSMenu).map(ObjectIdentifier.init)
                MainActor.assumeIsolated { self?.menuChanged(changed) }
            }
        }
    }

    /// Like a native menu it goes when the app, the keyboard or its window goes elsewhere.
    private func watchEndings(of window: NSWindow) {
        let endings: [(NSNotification.Name, NSWindow?)] = [
            (NSApplication.didResignActiveNotification, nil), (NSWindow.didBecomeKeyNotification, nil),
            (NSWindow.didResignKeyNotification, window), (NSWindow.willCloseNotification, window),
        ]
        observers += endings.map { name, object in
            NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            }
        }
    }

    /// Several items often change at once: they are read together, a moment later.
    private func menuChanged(_ changed: ObjectIdentifier?) {
        guard !isRefreshing, let changed, levels.contains(where: { ObjectIdentifier($0.menu) == changed }) else { return }
        isRefreshing = true
        Task { [weak self] in
            self?.refresh()
            self?.isRefreshing = false
        }
    }

    private func refresh() {
        for (index, level) in levels.enumerated() {
            guard levels.indices.contains(index) else { return }
            Self.validate(level.menu)
            // One that can no longer be copied is put away rather than shown with a hole in it.
            guard Self.canCopy(level.menu) else { return close() }
            level.reload()
            if levels.indices.contains(index + 1), level.target(for: levels[index + 1].menu) == nil { trim(to: index + 1) }
        }
    }
}

// MARK: - One level

/// One panel: the menu or an open submenu, what is typed to find in it, and the row that is lit.
@MainActor
private final class GlowMenuLevel {
    let menu: NSMenu
    let panel: GlowMenuPanel
    let list = GlowMenuList()
    private let scroll = NSScrollView()
    private(set) var layout: GlowMenuLayout
    private(set) var query = ""
    private(set) var highlighted: GlowMenuTarget?
    private let corner: NSPoint
    /// The row this submenu opened from, on screen.
    private let origin: NSRect?

    init(menu: NSMenu, corner: NSPoint, beside origin: NSRect?) {
        self.menu = menu
        self.corner = corner
        self.origin = origin
        layout = GlowMenuLayout(menu: menu, query: "", showsQuick: origin == nil)
        panel = GlowMenuPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let glass = NSHostingView(rootView: Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).floatingSurface())
        // The panel's size comes from the rows, never from the glass behind them.
        glass.sizingOptions = []
        let content = NSView()
        scroll.drawsBackground = false
        scroll.documentView = list
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        for view in [glass, scroll] {
            view.autoresizingMask = [.width, .height]
            content.addSubview(view)
        }
        panel.contentView = content
        list.menuTitle = menu.title
        place()
    }

    func show() {
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.duration(Motion.quick)
            panel.animator().alphaValue = 1
        }
    }

    func highlight(_ target: GlowMenuTarget?) {
        guard target != highlighted else { return }
        highlighted = target
        list.highlighted = target
        menu.delegate?.menu?(menu, willHighlight: target.flatMap { layout.row($0)?.item })
    }

    func find(_ query: String) {
        self.query = query
        highlight(nil)
        rebuild()
        if !query.isEmpty { moveToFirst() }
    }

    /// The same item stays lit; if it was made anew, the one with its name.
    func reload() {
        let before = highlighted.flatMap { layout.row($0) }
        highlight(nil)
        rebuild()
        guard let before else { return }
        let rows = layout.rows
        let index = rows.firstIndex { $0.item != nil && $0.item === before.item }
            ?? rows.firstIndex { $0.isEnabled && $0.title == before.title }
        highlight(index.map(GlowMenuTarget.row))
    }

    func target(for submenu: NSMenu) -> GlowMenuTarget? {
        layout.rows.firstIndex { $0.item?.submenu === submenu }.map(GlowMenuTarget.row)
    }

    func target(at screenPoint: NSPoint) -> GlowMenuTarget? {
        layout.target(at: list.convert(panel.convertPoint(fromScreen: screenPoint), from: nil))
    }

    func screenFrame(of row: GlowMenuRow) -> NSRect { panel.convertToScreen(list.convert(row.frame, to: nil)) }

    // MARK: Moving

    func moveToFirst() { move(to: layout.targets.first { if case .row = $0 { return true } else { return false } }) }
    func moveToLast() { move(to: layout.targets.last) }

    /// Down from the big buttons goes to the first row, and up from it back to them.
    func step(_ by: Int) {
        let rows = layout.targets.filter { if case .row = $0 { return true } else { return false } }
        switch highlighted {
        case nil: by > 0 ? moveToFirst() : moveToLast()
        case .quick?: if by > 0 { moveToFirst() }
        case let target?:
            guard let index = rows.firstIndex(of: target) else { return moveToFirst() }
            if rows.indices.contains(index + by) { move(to: rows[index + by]) } else if by < 0, !layout.quick.isEmpty { move(to: .quick(0)) }
        }
    }

    func stepQuick(_ by: Int) {
        guard case .quick(let index)? = highlighted, layout.quick.indices.contains(index + by) else { return }
        move(to: .quick(index + by))
    }

    private func move(to target: GlowMenuTarget?) {
        highlight(target)
        if let target, let row = layout.row(target) { list.scrollToVisible(row.frame.insetBy(dx: 0, dy: -Space.s)) }
    }

    // MARK: Placing

    private func rebuild() {
        layout = GlowMenuLayout(menu: menu, query: query, showsQuick: origin == nil)
        place()
    }

    /// Inside the screen: moved up where there is no room below, to the row's other side where
    /// there is none beside it, and scrolling when it is taller than the screen.
    private func place() {
        let screen = NSScreen.screens.first { $0.frame.contains(corner) } ?? NSScreen.main
        let visible = (screen?.visibleFrame ?? NSRect(origin: corner, size: layout.size)).insetBy(dx: Space.xs, dy: Space.xs)
        let size = NSSize(width: layout.size.width, height: min(layout.size.height, visible.height))
        var x = corner.x
        if let origin, x + size.width > visible.maxX { x = origin.minX - size.width }
        x = max(visible.minX, min(x, visible.maxX - size.width))
        // A submenu's first row lines up with the row it came from.
        let top = min(corner.y + (origin == nil ? 0 : GlowMenuLayout.inset), visible.maxY)
        let y = max(visible.minY, top - size.height)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: false)
        panel.contentView?.subviews.forEach { $0.frame = NSRect(origin: .zero, size: size) }
        list.frame = NSRect(origin: .zero, size: layout.size)
        list.content = layout
        list.highlighted = highlighted
        panel.invalidateShadow()
    }
}

private final class GlowMenuPanel: NSPanel {
    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        allowsToolTipsWhenApplicationIsInactive = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// A menu opened from a modal alert or sheet still takes clicks.
    override var worksWhenModal: Bool { get { true } set {} }
}

// MARK: - Layout

private enum GlowMenuTarget: Equatable {
    case quick(Int), row(Int)
}

private struct GlowMenuRow {
    enum Kind { case item, heading, note, separator, find }
    let kind: Kind
    var item: NSMenuItem?
    var title = ""
    /// Under the title: the item's own subtitle, or the submenu a found item is in.
    var detail: String?
    var frame = NSRect.zero

    @MainActor var isEnabled: Bool { kind == .item && item?.isEnabled == true }
}

/// Where every row goes. The heights are known from the items, so nothing is measured on screen.
@MainActor
private struct GlowMenuLayout {
    private(set) var rows: [GlowMenuRow] = []
    /// The most used actions, as big buttons. They keep their rows too, so no row ever moves.
    private(set) var quick: [GlowMenuRow] = []
    private(set) var size = NSSize.zero
    let hasStates: Bool
    let hasImages: Bool

    static let inset = Space.s
    static let icon = Size.mark
    private static let minWidth: CGFloat = 220
    private static let maxWidth: CGFloat = 440
    private static let quickHeight: CGFloat = 58

    init(menu: NSMenu, query: String, showsQuick: Bool) {
        rows = query.isEmpty ? Self.rows(of: menu) : Self.found(query, in: menu)
        hasStates = rows.contains { $0.item.map { $0.state != .off } ?? false }
        hasImages = rows.contains { $0.kind == .item && $0.item?.image != nil }
        if showsQuick, query.isEmpty { quick = Self.mostUsed(rows) }
        let width = min(max(rows.map { naturalWidth($0) }.max() ?? 0, Self.minWidth), Self.maxWidth)
        var y = Self.inset
        if !quick.isEmpty {
            let gap = Space.s, inner = width - Self.inset * 2
            let side = (inner - gap * CGFloat(quick.count - 1)) / CGFloat(quick.count)
            for index in quick.indices {
                quick[index].frame = NSRect(x: Self.inset + (side + gap) * CGFloat(index), y: y, width: side, height: Self.quickHeight)
            }
            y += Self.quickHeight + Space.s
        }
        for index in rows.indices {
            let height = self.height(of: rows[index], width: width)
            rows[index].frame = NSRect(x: Self.inset, y: y, width: width - Self.inset * 2, height: height)
            y += height
        }
        size = NSSize(width: width, height: y + Self.inset)
    }

    /// Everything the pointer or the arrows can land on, in reading order.
    var targets: [GlowMenuTarget] {
        quick.indices.map(GlowMenuTarget.quick) + rows.indices.filter { rows[$0].isEnabled }.map(GlowMenuTarget.row)
    }

    func row(_ target: GlowMenuTarget) -> GlowMenuRow? {
        switch target {
        case .quick(let index): return quick.indices.contains(index) ? quick[index] : nil
        case .row(let index): return rows.indices.contains(index) ? rows[index] : nil
        }
    }

    func target(at point: NSPoint) -> GlowMenuTarget? {
        targets.first { row($0)?.frame.contains(point) == true }
    }

    /// Where a row's title starts, from the row's own edge.
    func textInset(of row: GlowMenuRow) -> CGFloat {
        let column = Self.icon + Space.s
        guard row.kind == .item else { return Space.m }
        return Space.m + (hasStates ? column : 0) + (hasImages ? column : 0) + CGFloat(row.item?.indentationLevel ?? 0) * Space.m
    }

    // MARK: Reading the items

    private static func rows(of menu: NSMenu) -> [GlowMenuRow] {
        var rows: [GlowMenuRow] = []
        for item in menu.items where !item.isHidden {
            if item.isSeparatorItem {
                // As in a native menu: none first, and never two together.
                if let last = rows.last, last.kind != .separator { rows.append(GlowMenuRow(kind: .separator)) }
            } else if item.isSectionHeader {
                rows.append(GlowMenuRow(kind: .heading, title: item.title))
            } else if item.action == nil, item.submenu == nil {
                rows.append(GlowMenuRow(kind: .note, item: item, title: item.title))
            } else {
                rows.append(GlowMenuRow(kind: .item, item: item, title: item.title, detail: item.subtitle))
            }
        }
        if rows.last?.kind == .separator { rows.removeLast() }
        return rows
    }

    /// Items whose name has every typed word, in the menu's order, those of submenus with their path.
    private static func found(_ query: String, in menu: NSMenu) -> [GlowMenuRow] {
        let words = query.split(separator: " ").map(String.init)
        func search(_ menu: NSMenu, _ path: [String]) -> [GlowMenuRow] {
            menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.flatMap { item -> [GlowMenuRow] in
                if let submenu = item.submenu {
                    return item.isEnabled ? search(submenu, path + [item.title]) : []
                }
                let name = (path + [item.title]).joined(separator: " ")
                guard item.action != nil, words.allSatisfy({ name.localizedStandardContains($0) }) else { return [] }
                let detail = path.isEmpty ? item.subtitle : path.joined(separator: " › ")
                return [GlowMenuRow(kind: .item, item: item, title: item.title, detail: detail)]
            }
        }
        let matches = search(menu, [])
        let head = [GlowMenuRow(kind: .find, title: query)]
        return head + (matches.isEmpty ? [GlowMenuRow(kind: .note, title: "No matches")] : matches)
    }

    /// Up to four, each run a few times before, in the menu's own order. Only things to do, which
    /// carry an icon: a list of choices, like models, gets none. Short menus don't need them.
    private static func mostUsed(_ rows: [GlowMenuRow]) -> [GlowMenuRow] {
        let actions = rows.filter { $0.kind == .item }
        guard actions.count >= 6 else { return [] }
        var used: [(index: Int, uses: Int)] = []
        for (index, row) in actions.enumerated() {
            guard row.isEnabled, let item = row.item, item.image != nil, item.submenu == nil, item.state == .off else { continue }
            let uses = GlowMenuUses.uses(item)
            if uses >= 3 { used.append((index: index, uses: uses)) }
        }
        guard used.count >= 2 else { return [] }
        used.sort { $0.uses == $1.uses ? $0.index < $1.index : $0.uses > $1.uses }
        return used.prefix(4).map { $0.index }.sorted().map { actions[$0] }
    }

    // MARK: Sizes

    private func naturalWidth(_ row: GlowMenuRow) -> CGFloat {
        let font: [NSAttributedString.Key: Any] = [.font: Typeface.bodyNS]
        func width(_ text: String) -> CGFloat { ceil((text as NSString).size(withAttributes: font).width) }
        var content = max(width(row.title), row.detail.map(width) ?? 0)
        if row.kind == .find { content += Self.icon + Space.s }
        if let item = row.item, row.kind == .item {
            let trailing = [GlowMenuShortcut.text(of: item), item.badge?.stringValue].compactMap { $0 }.filter { !$0.isEmpty }
            content += trailing.reduce(0) { $0 + width($1) + Space.l }
            if item.submenu != nil { content += Self.icon + Space.s }
        }
        return content + textInset(of: row) + Space.m + Self.inset * 2 + 1
    }

    private func height(of row: GlowMenuRow, width: CGFloat) -> CGFloat {
        switch row.kind {
        case .separator: return Space.m + Size.hairline
        case .heading: return 26
        case .find: return 34
        case .item: return row.detail == nil ? 32 : 46
        case .note:
            // A sentence, like why a list can't be read, is shown whole.
            let room = NSSize(width: width - Self.inset * 2 - Space.m * 2, height: .greatestFiniteMagnitude)
            let text = (row.title as NSString).boundingRect(with: room, options: .usesLineFragmentOrigin,
                                                               attributes: [.font: Typeface.bodyNS], context: nil)
            return max(28, ceil(text.height) + Space.m)
        }
    }
}

/// How often each action was run from a floating menu, to choose the big buttons.
@MainActor
private enum GlowMenuUses {
    private static let key = "glowMenuUses"
    private static let limit = 200

    static func uses(_ item: NSMenuItem) -> Int { (stored[name(item)]) ?? 0 }

    static func count(_ item: NSMenuItem) {
        // Choices are not actions, and are never big buttons.
        guard item.image != nil else { return }
        var all = stored
        all[name(item), default: 0] += 1
        if all.count > limit, let least = all.filter({ $0.key != name(item) }).min(by: { $0.value < $1.value }) { all[least.key] = nil }
        UserDefaults.standard.set(all, forKey: key)
    }

    private static var stored: [String: Int] { UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:] }

    private static func name(_ item: NSMenuItem) -> String {
        [item.menu?.title ?? "", item.action.map(NSStringFromSelector) ?? "", item.title].joined(separator: "|")
    }
}

/// Shortcuts as a menu writes them, and which item a key press means.
@MainActor
private enum GlowMenuShortcut {
    private static let names: [String: String] = [
        "\r": "↩", "\u{3}": "⌤", "\u{1b}": "⎋", "\t": "⇥", "\u{8}": "⌫", "\u{7f}": "⌫", " ": "Space",
        "\u{F700}": "↑", "\u{F701}": "↓", "\u{F702}": "←", "\u{F703}": "→", "\u{F728}": "⌦",
        "\u{F729}": "↖", "\u{F72B}": "↘", "\u{F72C}": "⇞", "\u{F72D}": "⇟",
    ]

    static func text(of item: NSMenuItem) -> String {
        guard let key = item.keyEquivalent.unicodeScalars.first else { return "" }
        let marks: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let held = modifiers(of: item)
        let functionKey = (0xF704...0xF726).contains(key.value) ? "F\(key.value - 0xF703)" : nil
        return marks.filter { held.contains($0.0) }.map(\.1).joined()
            + (names[item.keyEquivalent] ?? functionKey ?? item.keyEquivalent.uppercased())
    }

    static func item(for event: NSEvent, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items where !item.isHidden && item.isEnabled {
            if let submenu = item.submenu {
                if let found = self.item(for: event, in: submenu) { return found }
            } else if item.action != nil, matches(event, item) {
                return item
            }
        }
        return nil
    }

    private static func matches(_ event: NSEvent, _ item: NSMenuItem) -> Bool {
        guard !item.keyEquivalent.isEmpty, let typed = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return typed == item.keyEquivalent.lowercased() && held == modifiers(of: item)
    }

    /// A capital letter as the key means Shift is held.
    private static func modifiers(of item: NSMenuItem) -> NSEvent.ModifierFlags {
        let key = item.keyEquivalent
        let held = item.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift])
        return key != key.lowercased() ? held.union(.shift) : held
    }
}

// MARK: - Drawing

/// Every row of one panel in one view: it is drawn when something changes and costs nothing after.
private final class GlowMenuList: NSView, NSViewToolTipOwner {
    /// Not `layout`: every NSView has a method of that name.
    var content: GlowMenuLayout? { didSet { contentChanged() } }
    var highlighted: GlowMenuTarget? { didSet { if highlighted != oldValue { needsDisplay = true } } }
    var menuTitle = ""
    var onPointer: (GlowMenuTarget?) -> Void = { _ in }
    var onPress: (GlowMenuTarget) -> Void = { _ in }
    private var elements: [GlowMenuElement] = []

    override var isFlipped: Bool { true }

    private func contentChanged() {
        needsDisplay = true
        removeAllToolTips()
        for row in content?.rows ?? [] where row.item?.toolTip?.isEmpty == false || row.kind == .item {
            _ = addToolTip(row.frame, owner: self, userData: nil)
        }
        elements = (content?.rows ?? []).enumerated().compactMap { index, row in
            guard row.kind != .separator else { return nil }
            return GlowMenuElement(row: row, in: self) { [weak self] in self?.onPress(.row(index)) }
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.menu)
        setAccessibilityLabel(menuTitle)
        setAccessibilityChildren(elements)
    }

    /// The item's own help, or its whole name where that was cut short.
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let row = content?.rows.first(where: { $0.frame.contains(point) }) else { return "" }
        if let help = row.item?.toolTip, !help.isEmpty { return help }
        let width = (row.title as NSString).size(withAttributes: [.font: Typeface.bodyNS]).width
        return width > row.frame.width - (content?.textInset(of: row) ?? 0) - Space.m ? row.title : ""
    }

    // MARK: The pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // Always: the panel is never key, and Quick Ask is used from other apps.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { onPointer(content?.target(at: convert(event.locationInWindow, from: nil))) }
    override func mouseExited(with event: NSEvent) { onPointer(nil) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let layout = content else { return }
        for (index, row) in layout.quick.enumerated() where row.frame.intersects(dirtyRect) {
            drawQuick(row, isLit: highlighted == .quick(index))
        }
        for (index, row) in layout.rows.enumerated() where row.frame.intersects(dirtyRect) {
            switch row.kind {
            case .separator:
                Ink.hairline.set()
                NSRect(x: row.frame.minX + Space.m, y: row.frame.midY, width: row.frame.width - Space.m * 2, height: Size.hairline).fill(using: .sourceOver)
            case .heading: line(row.title, in: row.frame.insetBy(dx: Space.m, dy: 0), Ink.muted)
            case .note: note(row)
            case .find: drawFind(row)
            case .item: drawItem(row, layout, isLit: highlighted == .row(index))
            }
        }
    }

    private func drawQuick(_ row: GlowMenuRow, isLit: Bool) {
        fill(row.frame, isLit ? Ink.raised : Ink.surface)
        let side = GlowMenuLayout.icon
        if let image = row.item?.image {
            draw(image, in: NSRect(x: row.frame.midX - side / 2, y: row.frame.minY + Space.s + Space.xxs, width: side, height: side), Ink.text)
        }
        let label = NSRect(x: row.frame.minX + Space.xs, y: row.frame.maxY - Space.xl - Space.xs, width: row.frame.width - Space.s, height: Space.xl)
        line(row.title, in: label, Ink.text, .center)
    }

    private func drawFind(_ row: GlowMenuRow) {
        let side = GlowMenuLayout.icon
        let box = NSRect(x: row.frame.minX + Space.m, y: row.frame.midY - side / 2, width: side, height: side)
        if let glass = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil) { draw(glass, in: box, Ink.muted) }
        let inset = Space.m + side + Space.s
        line(row.title, in: NSRect(x: row.frame.minX + inset, y: row.frame.minY, width: row.frame.width - inset - Space.m, height: row.frame.height), Ink.text)
    }

    private func drawItem(_ row: GlowMenuRow, _ layout: GlowMenuLayout, isLit: Bool) {
        guard let item = row.item else { return }
        if isLit { fill(row.frame, Ink.raised) }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if !item.isEnabled { NSGraphicsContext.current?.cgContext.setAlpha(0.45) }
        let side = GlowMenuLayout.icon, middle = row.frame.midY - side / 2
        var x = row.frame.minX + Space.m
        if layout.hasStates {
            let mark = item.state == .on ? "checkmark" : item.state == .mixed ? "minus" : nil
            if let image = mark.flatMap({ NSImage(systemSymbolName: $0, accessibilityDescription: nil) }) {
                draw(image, in: NSRect(x: x, y: middle, width: side, height: side).insetBy(dx: Space.xxs, dy: Space.xxs), Ink.text)
            }
            x += side + Space.s
        }
        if let image = item.image { draw(image, in: NSRect(x: x, y: middle, width: side, height: side), Ink.text) }
        let left = row.frame.minX + layout.textInset(of: row)
        let right = drawTrailing(item, row.frame)
        let text = NSRect(x: left, y: row.frame.minY, width: max(0, right - left), height: row.frame.height)
        guard let detail = row.detail else { return line(row.title, in: text, Ink.text) }
        let half = (text.height - Space.s) / 2
        line(row.title, in: NSRect(x: text.minX, y: text.minY + Space.xs, width: text.width, height: half), Ink.text)
        line(detail, in: NSRect(x: text.minX, y: text.minY + Space.xs + half, width: text.width, height: half), Ink.muted)
    }

    /// The submenu's arrow, the shortcut and the badge, from the right. Returns where they begin.
    private func drawTrailing(_ item: NSMenuItem, _ frame: NSRect) -> CGFloat {
        var right = frame.maxX - Space.m
        if item.submenu != nil, let arrow = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil) {
            let side = Size.stateGlyph
            draw(arrow, in: NSRect(x: right - side, y: frame.midY - side / 2, width: side, height: side).insetBy(dx: Space.xxs, dy: Space.xxs), Ink.muted)
            right -= side + Space.s
        }
        for text in [GlowMenuShortcut.text(of: item), item.badge?.stringValue ?? ""] where !text.isEmpty {
            let width = ceil((text as NSString).size(withAttributes: [.font: Typeface.bodyNS]).width) + 1
            line(text, in: NSRect(x: right - width, y: frame.minY, width: width, height: frame.height), Ink.faint)
            right -= width + Space.l
        }
        return right
    }

    private func note(_ row: GlowMenuRow) {
        let room = row.frame.insetBy(dx: Space.m, dy: Space.xs + Space.xxs)
        (row.title as NSString).draw(with: room, options: .usesLineFragmentOrigin,
                                     attributes: [.font: Typeface.bodyNS, .foregroundColor: Ink.muted], context: nil)
    }

    /// One line, in the middle of `rect`'s height.
    private func line(_ text: String, in rect: NSRect, _ color: NSColor, _ alignment: NSTextAlignment = .natural) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        style.alignment = alignment
        let attributes: [NSAttributedString.Key: Any] = [.font: Typeface.bodyNS, .foregroundColor: color, .paragraphStyle: style]
        let height = ceil((text as NSString).size(withAttributes: attributes).height)
        (text as NSString).draw(in: NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height), withAttributes: attributes)
    }

    private func fill(_ rect: NSRect, _ color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: Radius.row, yRadius: Radius.row).fill()
    }

    /// Fitted into `box`. Symbols take the text's colour; an app's icon keeps its own.
    private func draw(_ image: NSImage, in box: NSRect, _ tint: NSColor) {
        guard image.size.width > 0, image.size.height > 0 else { return }
        let scale = min(box.width / image.size.width, box.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let rect = NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height)
        var drawn = image
        if image.isTemplate {
            drawn = NSImage(size: size, flipped: false) { bounds in
                image.draw(in: bounds)
                tint.set()
                bounds.fill(using: .sourceAtop)
                return true
            }
        }
        drawn.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// A row for assistive apps that press things by name.
private final class GlowMenuElement: NSAccessibilityElement {
    private let press: () -> Void

    @MainActor init(row: GlowMenuRow, in view: NSView, press: @escaping () -> Void) {
        self.press = press
        super.init()
        setAccessibilityParent(view)
        setAccessibilityRole(row.kind == .item ? .menuItem : .staticText)
        setAccessibilityLabel([row.title, row.detail].compactMap { $0 }.joined(separator: ", "))
        setAccessibilityHelp(row.item?.toolTip)
        setAccessibilityEnabled(row.isEnabled)
        if row.item?.state == .on { setAccessibilityValue("Selected") }
        // The parent's own space starts at the bottom.
        let frame = row.frame
        setAccessibilityFrameInParentSpace(NSRect(x: frame.minX, y: view.bounds.height - frame.maxY, width: frame.width, height: frame.height))
    }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }
}

// MARK: - From SwiftUI

/// A menu item that runs a closure.
final class GlowMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, symbol: String? = nil, detail: String? = nil, chosen: Bool = false, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(chosenItem), keyEquivalent: "")
        target = self
        state = chosen ? .on : .off
        subtitle = detail
        image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Made in code only") }

    @objc private func chosenItem() { run() }
}

extension NSMenuItem {
    /// A line that only says something.
    static func note(_ text: String) -> NSMenuItem { NSMenuItem(title: text, action: nil, keyEquivalent: "") }

    static func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
}

/// A menu whose items are worked out when it opens, and again while it is open when `changes` says so.
final class GlowLiveMenu: NSMenu, NSMenuDelegate {
    private let make: () -> [NSMenuItem]
    private var watching: AnyCancellable?

    init(_ title: String, changes: AnyPublisher<Void, Never>? = nil, items: @escaping () -> [NSMenuItem]) {
        make = items
        super.init(title: title)
        delegate = self
        // A published value changes just after it says so.
        watching = changes?.receive(on: DispatchQueue.main).sink { [weak self] in
            MainActor.assumeIsolated { self?.fill() }
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Made in code only") }

    func menuNeedsUpdate(_ menu: NSMenu) { fill() }

    private func fill() {
        removeAllItems()
        make().forEach(addItem)
    }
}

/// A button that draws itself, and dims the moment it is pressed.
struct GlowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
    }
}

/// A SwiftUI button that opens a floating glass menu under itself. The menu is made on each click.
struct GlowMenuButton<Label: View>: View {
    let menu: () -> NSMenu
    @ViewBuilder let label: () -> Label
    @State private var anchor = GlowMenuAnchor.Holder()

    var body: some View {
        Button {
            guard let view = anchor.view else { return }
            let below = view.isFlipped ? view.bounds.maxY + Space.xs : view.bounds.minY - Space.xs
            GlowMenu.show(menu(), from: view, at: NSPoint(x: view.bounds.minX, y: below))
        } label: {
            label().contentShape(Rectangle())
        }
        .buttonStyle(GlowPressStyle())
        .background(GlowMenuAnchor(holder: anchor))
        .accessibilityHint("Opens a menu")
    }
}

/// A form's pop-up: what is chosen, in a sunken field, with its menu under it.
struct GlowMenuField: View {
    /// For VoiceOver; the form shows it beside the field.
    let name: String
    let value: String
    let truncation: Text.TruncationMode
    let menu: () -> NSMenu
    @State private var hovering = false

    init(name: String, value: String, truncation: Text.TruncationMode = .tail, menu: @escaping () -> NSMenu) {
        (self.name, self.value, self.truncation, self.menu) = (name, value, truncation, menu)
    }

    var body: some View {
        GlowMenuButton(menu: menu) {
            HStack(spacing: Space.s) {
                Text(value).font(Typeface.body).foregroundStyle(Tone.text).lineLimit(1).truncationMode(truncation)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(Typeface.micro).foregroundStyle(Tone.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, Space.m)
            .frame(height: Space.xxl)
            .background(hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .well()
        }
        .onHover { hovering = $0 }
        .accessibilityLabel(name)
        .accessibilityValue(value)
    }
}

/// A small pop-up beside a setting's words: what is chosen, on a soft capsule as wide as it needs, with its menu under it.
struct GlowChoice<Value: Hashable>: View {
    struct Option {
        let value: Value
        let title: String
        var isEnabled = true

        init(_ value: Value, _ title: String, isEnabled: Bool = true) { (self.value, self.title, self.isEnabled) = (value, title, isEnabled) }
    }

    /// For VoiceOver; the row shows it beside the control.
    let name: String
    @Binding var selection: Value
    let options: [Option]
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    init(_ name: String, selection: Binding<Value>, options: [Option]) {
        (self.name, self._selection, self.options) = (name, selection, options)
    }

    private var chosen: String { options.first { $0.value == selection }?.title ?? "Choose…" }

    var body: some View {
        GlowMenuButton(menu: menu) {
            HStack(spacing: Space.s) {
                Text(chosen).font(Typeface.callout).foregroundStyle(Tone.text).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(Typeface.micro).foregroundStyle(Tone.muted).accessibilityHidden(true)
            }
            .padding(.horizontal, Space.m)
            .frame(height: Size.button)
            .background(hovering ? Tone.raised : Tone.surface, in: Capsule())
        }
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .accessibilityLabel(name)
        .accessibilityValue(chosen)
    }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for option in options {
            let item = GlowMenuItem(option.title, chosen: option.value == selection) { selection = option.value }
            item.isEnabled = option.isEnabled
            menu.addItem(item)
        }
        return menu
    }
}

/// Tells AppKit where a SwiftUI button is.
private struct GlowMenuAnchor: NSViewRepresentable {
    final class Holder { weak var view: NSView? }
    let holder: Holder

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        holder.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { holder.view = view }
}
