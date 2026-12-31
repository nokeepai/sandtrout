import XCTest
@testable import Sandtrout

@MainActor
final class SettingsTableTests: XCTestCase {
    func testEverySettingIsFoundByItsNameItsKeyAndItsWords() {
        for setting in SettingsTable.all {
            for query in [setting.name, setting.key, setting.words, setting.name.uppercased(), "  " + setting.name + " "] {
                XCTAssertTrue(SettingsTable.matching(query).contains { $0.key == setting.key }, "\(setting.key) by \"\(query)\"")
            }
        }
        XCTAssertEqual(SettingsTable.matching("").count, SettingsTable.all.count)
        XCTAssertTrue(SettingsTable.matching("no such thing").isEmpty)
    }

    func testTheWordsPeopleUseFindTheRightOne() {
        for (query, key) in [("dark", "app.theme"), ("cursor", "app.editor"), ("hotkey", "app.quick_ask"), ("permission", "agents.mode"),
                             ("undo", "mac.checkpoints"), ("ram", "mac.free_memory"), ("login", "accounts"), ("ssh", "server.connection"),
                             ("gh push", "server.github"), ("browser", "access.chrome"), ("wifi", "link"), ("model", "sumi.model"), ("phone", "sumi.phone"), ("chat", "sumi.chat"), ("pages", "app.pages"), ("zsh", "app.ht"), ("run on this mac", "agents.on_mac"), ("project location", "agents.place")] {
            XCTAssertTrue(SettingsTable.matching(query).contains { $0.key == key }, "\"\(query)\" should find \(key)")
        }
    }

    func testKeysAreUniqueAndFitWhatTheServiceKeeps() {
        XCTAssertEqual(Set(SettingsTable.all.map(\.key)).count, SettingsTable.all.count)
        for setting in SettingsTable.all where setting.canBeAskedFor {
            XCTAssertLessThanOrEqual(setting.key.count, 60)
            XCTAssertLessThanOrEqual(setting.name.count, 100)
            XCTAssertLessThanOrEqual(setting.about.count + 1 + setting.more.count, 300)
            XCTAssertLessThanOrEqual(setting.words.count, 300)
            XCTAssertTrue(setting.values.contains { $0.name == setting.value }, "\(setting.key) has a value it doesn't allow")
        }
    }

    /// A row says what it does in one line; the rest is under "More". A permission mode explains itself in full.
    func testARowSaysWhatItDoesInOneLine() {
        for setting in SettingsTable.all where setting.key != "agents.mode" {
            XCTAssertFalse(setting.about.isEmpty, setting.key)
            XCTAssertLessThanOrEqual(setting.about.split(separator: " ").count, 13, setting.key)
        }
        XCTAssertTrue(SettingsTable.matching("background tasks").contains { $0.key == "mac.sleep_idle" }, "search looks under More too")
    }

    /// The whole list, so that adding one to it is a decision. Never here: permission modes, helpers,
    /// what agents may use, accounts and sign-ins, limits.
    func testOnlyTheseCanBeAskedFor() {
        XCTAssertEqual(Set(SettingsTable.report.compactMap { $0["key"]?.text }),
                       ["app.theme", "app.editor", "app.quick_ask", "mac.sleep_idle"])
    }

    func testAChangeThatMayNotBeAskedForDoesNothingWhateverTheServerSends() {
        var changes: [String] = []
        func setting(_ key: String, asked: Bool, sticks: Bool = true) -> Setting {
            Setting(key: key, group: .app, name: "Colour", about: "", words: "", canBeAskedFor: asked,
                    control: .choice(values: { [Setting.Value(name: "red", title: "Red"), Setting.Value(name: "blue", title: "Blue")] },
                                     get: { sticks ? changes.last ?? "red" : "red" }, set: { changes.append($0) }))
        }
        let table = [setting("closed", asked: false), setting("open", asked: true), setting("stuck", asked: true, sticks: false)]
        XCTAssertFalse(SettingsTable.change("closed", to: "blue", in: table).worked)
        XCTAssertFalse(SettingsTable.change("unknown", to: "blue", in: table).worked)
        XCTAssertFalse(SettingsTable.change("open", to: "green", in: table).worked)
        XCTAssertEqual(changes, [])
        let done = SettingsTable.change("open", to: "blue", in: table)
        XCTAssertTrue(done.worked)
        XCTAssertEqual(done.text, "Colour was red and is now blue.")
        XCTAssertFalse(SettingsTable.change("stuck", to: "blue", in: table).worked, "it says so when the change didn't take")
        for key in ["sumi.chat", "app.pages", "sumi.cli", "mac.free_memory", "agents.on_mac", "agents.mode", "access.chrome", "agents.setup", "mac.checkpoints", "accounts", "server.github"] {
            XCTAssertFalse(SettingsTable.change(key, to: "on").worked, key)
        }
    }

    func testTheChatAndThePagesAreSwitchedByTheKeysTheSidebarReads() throws {
        for (key, stored) in [("sumi.chat", SidebarPlace.naibKey), ("app.pages", SidebarPlace.pagesKey)] {
            let before = UserDefaults.standard.object(forKey: stored)
            defer { UserDefaults.standard.set(before, forKey: stored) }
            let setting = try XCTUnwrap(SettingsTable.all.first { $0.key == key })
            for value in ["on", "off"] {
                setting.set(value)
                XCTAssertEqual(UserDefaults.standard.bool(forKey: stored), value == "on")
                XCTAssertEqual(setting.value, value)
            }
        }
    }

    func testOnlySettingsWithMoreToThemHaveAPage() {
        XCTAssertNil(SettingsWindow.page(for: .general))
        XCTAssertNil(SettingsWindow.page(for: .integrations))
        XCTAssertEqual(SettingsWindow.page(for: .cloud), .cloud)
    }
}
