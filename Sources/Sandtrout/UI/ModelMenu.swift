import AppKit
import Combine
import SwiftUI

/// The sidebar composer's model menu: one CLI's models and effort, or a submenu for each when
/// several take the task.
struct ModelMenu: View {
    @ObservedObject var picker: ModelPicker
    let kinds: [SessionKind]

    private var isDefault: Bool { kinds.allSatisfy { picker.choice($0).isDefault } }

    private var summary: String {
        kinds.count == 1 ? picker.summary(kinds[0]) : kinds.map { "\($0.displayName): \(picker.summary($0))" }.joined(separator: ", ")
    }

    var body: some View {
        GlowMenuButton(menu: { ModelItems(picker: picker).menu(kinds) }) {
            if kinds.count == 1, !isDefault {
                Text(picker.summary(kinds[0])).lineLimit(1)
            } else {
                Image(systemName: "cpu")
            }
        }
        .foregroundStyle(isDefault ? Tone.faint : Tone.text)
        .fixedSize()
        .help("Model: " + summary)
        .accessibilityLabel("Model: " + summary)
    }
}

/// The New Terminal sheet's model field.
struct ModelField: View {
    @ObservedObject var picker: ModelPicker
    let kind: SessionKind

    var body: some View {
        GlowMenuField(name: "Model", value: picker.summary(kind)) { ModelItems(picker: picker).menu([kind]) }
            .help("The model and effort this maker starts on")
    }
}

/// The items of a model menu. They are made again while it is open: the lists come in one by one.
@MainActor
private struct ModelItems {
    let picker: ModelPicker

    func menu(_ kinds: [SessionKind]) -> NSMenu {
        let changes = picker.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        return GlowLiveMenu("Model", changes: changes) {
            guard kinds.count != 1 else { return items(kinds[0]) }
            return kinds.map { kind in NSMenuItem.submenu(kind.displayName, filled(kind.displayName, items(kind))) }
        }
    }

    private func filled(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        items.forEach { menu.addItem($0) }
        return menu
    }

    private func items(_ kind: SessionKind) -> [NSMenuItem] {
        let choice = picker.choice(kind)
        let catalog = picker.catalogs[kind]
        let listed = catalog?.listed ?? []
        var items: [NSMenuItem] = [
            GlowMenuItem(picker.defaultModelTitle(kind), chosen: choice.model == nil) { picker.chooseModel(nil, for: kind) },
            .separator(),
        ]
        if catalog == nil { items.append(.note("Reading \(kind.displayName)'s models…")) }
        if let problem = catalog?.problem { items.append(.note(problem)) }
        for model in listed {
            items.append(GlowMenuItem(model.title, chosen: choice.model == model.name) { picker.chooseModel(model.name, for: kind) })
        }
        if let name = choice.model, !listed.contains(where: { $0.name == name }) {
            items.append(GlowMenuItem(picker.modelTitle(kind), chosen: true) {})
        }
        items.append(GlowMenuItem("Other model…") {
            if let name = Self.askName(kind) { picker.chooseModel(name, for: kind) }
        })
        return items + effort(kind, choice.effort)
    }

    private func effort(_ kind: SessionKind, _ chosen: ReasoningEffort?) -> [NSMenuItem] {
        let levels = picker.efforts(kind)
        guard !levels.isEmpty || chosen != nil else { return [] }
        var items: [NSMenuItem] = [
            GlowMenuItem(picker.defaultEffortTitle(kind), chosen: chosen == nil) { picker.chooseEffort(nil, for: kind) },
            .separator(),
        ]
        for level in levels {
            items.append(GlowMenuItem(level.title, chosen: chosen == level) { picker.chooseEffort(level, for: kind) })
        }
        if let chosen, !levels.contains(chosen) { items.append(GlowMenuItem(chosen.title, chosen: true) {}) }
        return [.separator(), .submenu("Effort: " + (chosen?.title ?? picker.defaultEffortTitle(kind)), filled("Effort", items))]
    }

    /// A model the list doesn't have. The CLI is the judge of the name; Sandtrout refuses only what a
    /// shell could read as something else.
    private static func askName(_ kind: SessionKind) -> String? {
        let field = NSTextField(string: "")
        field.frame = NSRect(x: 0, y: 0, width: Size.picker, height: 24)
        var why = "Type the name the way \(kind.displayName) writes it."
        while true {
            let alert = NSAlert()
            alert.messageText = "Which model?"
            alert.informativeText = why
            alert.accessoryView = field
            alert.addButton(withTitle: "Use model")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            if let name = AgentOptions.validModel(field.stringValue) { return name }
            why = "That name can't be used. Use only letters, digits and - _ . : / [ ]"
        }
    }
}
