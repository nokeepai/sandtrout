import AppKit
import XCTest
@testable import Sandtrout

/// Settings › Your server: what each line says, and what its buttons do. Secrets live in a
/// `MemorySecretStore`. These tests use temporary SSH key pairs and never dial a VM.
@MainActor
final class CloudSetupTests: XCTestCase {
    nonisolated(unsafe) private var folder: URL!
    nonisolated(unsafe) private var secrets: MemorySecretStore!
    nonisolated(unsafe) private var savedDefaults: [String: Any] = [:]
    nonisolated private let defaultsKeys = [CloudSettings.dailyKey, CloudSettings.idleKey, CloudSettings.silentKey]

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-setup-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        secrets = MemorySecretStore()
        Vault.use(secrets)
        for key in defaultsKeys { savedDefaults[key] = UserDefaults.standard.object(forKey: key); UserDefaults.standard.removeObject(forKey: key) }
    }

    override func tearDown() {
        Vault.use(MemorySecretStore())
        try? FileManager.default.removeItem(at: folder)
        for key in defaultsKeys { UserDefaults.standard.set(savedDefaults[key], forKey: key) }
        super.tearDown()
    }

    private var sshKey: BoxSSHKey { BoxSSHKey(path: folder.appendingPathComponent("ssh/key").path) }

    private func make() -> (setup: CloudSetup, availability: CloudAvailability) {
        let ssh = sshKey, directory = folder!
        let availability = CloudAvailability(lookup: { DedicatedHost.configured(in: directory) != nil },
                                             sshKey: { CloudSetupFacts.publicKey(for: ssh) != nil })
        let setup = CloudSetup(availability: availability, sshKey: ssh, directory: directory)
        return (setup, availability)
    }

    private func write(_ name: String, _ text: String) throws {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

    // MARK: - Lines

    func testEachLineSaysWhetherItIsThere() {
        var facts = CloudSetupFacts()
        XCTAssertEqual(CloudSetupRow.row(.claude, facts).state, CloudSettings.usesClaudeToken ? .optional : .onHost)
        facts.usesClaudeToken = true
        func state(_ item: CloudSetupRow.Item) -> CloudSetupRow.State { CloudSetupRow.row(item, facts).state }
        XCTAssertEqual(state(.host), .missing)
        XCTAssertEqual(state(.sshKey), .missing)
        XCTAssertEqual(state(.claude), .optional, "a box starts without it")
        XCTAssertFalse(facts.isReady)
        facts.hostAddress = "127.0.0.1:2201"
        XCTAssertEqual(state(.host), .done)
        XCTAssertFalse(facts.isReady, "no way to reach a box yet")
        for half in [BoxSSHKey.State.noPublicKey, .noPrivateKey] {
            facts.sshKey = half
            XCTAssertEqual(state(.sshKey), .missing)
            XCTAssertFalse(facts.isReady)
        }
        facts.sshKey = .ready
        XCTAssertFalse(facts.isReady, "an unreadable public key blocks launch")
        facts.publicKey = "ssh-ed25519 test"
        XCTAssertEqual(state(.sshKey), .done)
        XCTAssertTrue(facts.isReady, "a Claude token isn't needed")
        facts.hasClaudeToken = true
        XCTAssertEqual(state(.claude), .done)
        XCTAssertEqual(state(.agy), .onHost)
        XCTAssertEqual(state(.codex), .onHost, "nothing goes before the user agreed")
        facts.sharesCodex = true
        XCTAssertEqual(state(.codex), .done)
    }

    // MARK: - Dedicated host

    func testSavedHostPinAndLocalKeyEnableCloudTogether() async throws {
        let (setup, availability) = make()
        await setup.makeSSHKey()
        XCTAssertTrue(availability.isKnown)
        XCTAssertFalse(availability.isReady)
        let key = try XCTUnwrap(setup.facts?.publicKey)
        XCTAssertFalse(key.hasSuffix(" tako"), "copy only the key, without comments")
        XCTAssertEqual(key + " tako", sshKey.publicKey)
        let pin = "127.0.0.1:2201 \(key)\n"
        try write("host.pub", pin)
        await setup.refresh()
        XCTAssertEqual(setup.row(.host).state, .done)
        XCTAssertTrue(setup.row(.host).detail.contains("127.0.0.1:2201"))
        XCTAssertTrue(availability.hasKey)
        XCTAssertTrue(availability.isReady)
        XCTAssertEqual(setup.facts?.isReady, true)
        let replaced = await setup.registerHost("other.invalid \(key)")
        XCTAssertFalse(replaced)
        XCTAssertEqual(read("host.pub"), pin)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("host.pub"))
        await setup.refresh()
        XCTAssertFalse(availability.hasKey)
        XCTAssertFalse(availability.isReady)
        XCTAssertEqual(setup.row(.host).state, .missing)
    }

    func testHostRegistrationNeedsLocalKeyAndValidPin() async throws {
        let (setup, availability) = make()
        await setup.refresh()
        let early = await setup.registerHost("untrusted")
        XCTAssertFalse(early)
        XCTAssertEqual(setup.notices[.host], .failed("Set up this Mac’s SSH key first."))
        await setup.makeSSHKey()
        for text in ["", "host.invalid ssh-ed25519 abc", "invalid host name"] {
            let saved = await setup.registerHost(text)
            XCTAssertFalse(saved)
            guard case .failed? = setup.notices[.host] else { return XCTFail("missing error") }
            XCTAssertNil(read("host.pub"))
        }
        XCTAssertFalse(availability.isReady)
    }

    func testMalformedPublicKeyCannotBeCopiedOrEnableCloud() async throws {
        let (setup, availability) = make()
        await setup.makeSSHKey()
        let key = try XCTUnwrap(setup.facts?.publicKey)
        try write("host.pub", "127.0.0.1:2201 \(key)")
        try write("ssh/key.pub", "unexpected private text")
        await setup.refresh()
        XCTAssertEqual(setup.row(.sshKey).state, .missing)
        XCTAssertNil(setup.facts?.publicKey)
        XCTAssertFalse(availability.isReady)
        XCTAssertEqual(setup.facts?.isReady, false)
    }

    func testDamagedRegistrationNeedsRepairAndCannotBeReplaced() async throws {
        let (setup, availability) = make()
        try write("host.pub", "broken key")
        await setup.makeSSHKey()
        XCTAssertFalse(availability.isReady)
        XCTAssertEqual(setup.row(.host).state, .missing)
        XCTAssertTrue(setup.row(.host).detail.contains("host.pub"))
        let key = try XCTUnwrap(setup.facts?.publicKey)
        let saved = await setup.registerHost("other.invalid \(key)")
        XCTAssertFalse(saved)
        XCTAssertEqual(read("host.pub"), "broken key")
        let doctor = try XCTUnwrap(CloudDoctor.gather(directory: folder))
        XCTAssertTrue(CloudDoctor.lines(doctor)[0].contains("host.pub"))
    }

    func testAKeychainThatSaysNoIsReported() async {
        let (setup, _) = make()
        secrets.failNext(SecretStoreError("The Keychain didn't save it: locked"))
        let saved = await setup.saveClaudeToken("sk-ant-oat01-test")
        XCTAssertFalse(saved)
        XCTAssertEqual(setup.notices[.claude], .failed("The Keychain didn't save it: locked"))
        XCTAssertNil(Vault.claudeOAuthToken())
    }

    // MARK: - Secrets in memory

    func testTheVaultReadsTheKeychainOnceAndForgetsWhatChanged() throws {
        try secrets.save("token_old", service: Vault.claudeTokenService)
        XCTAssertEqual(Vault.claudeOAuthToken(), "token_old")
        XCTAssertEqual(Vault.claudeOAuthToken(), "token_old")
        XCTAssertEqual(secrets.reads, 1)
        try Vault.save("token_new", service: Vault.claudeTokenService)
        XCTAssertEqual(Vault.claudeOAuthToken(), "token_new")
        XCTAssertEqual(secrets.reads, 1, "what was just typed isn't read back, which could ask the user")
        try Vault.remove(Vault.claudeTokenService)
        XCTAssertNil(Vault.claudeOAuthToken())
    }

    func testOnlyWholePlainTokensPass() {
        XCTAssertTrue(Vault.isPlainToken("sk-ant-oat01-aB_9"))
        for bad in ["", "a b", "a\n", "a\nb", "a'b", "$(id)"] { XCTAssertFalse(Vault.isPlainToken(bad), bad) }
    }

    // MARK: - SSH key

    func testTheSSHKeyIsMadeWhenMissingAndNeverReplaced() async throws {
        let (setup, _) = make()
        await setup.refresh()
        XCTAssertEqual(setup.row(.sshKey).state, .missing)
        await setup.makeSSHKey()
        XCTAssertNil(setup.notices[.sshKey])
        XCTAssertEqual(setup.row(.sshKey).state, .done)
        let made = try XCTUnwrap(sshKey.publicKey)
        XCTAssertTrue(made.hasPrefix("ssh-ed25519 "))
        XCTAssertTrue(made.hasSuffix(" tako"), "no user or host name in the comment")
        let mode = try FileManager.default.attributesOfItem(atPath: sshKey.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("ssh").path).sorted(), ["key", "key.pub"])
        let secret = read("ssh/key")
        await setup.makeSSHKey()
        XCTAssertEqual(read("ssh/key"), secret)

        // The public half alone is written again, from the private one.
        try FileManager.default.removeItem(atPath: sshKey.path + ".pub")
        XCTAssertEqual(sshKey.state, .noPublicKey)
        XCTAssertNil(sshKey.publicKey)
        await setup.makeSSHKey()
        XCTAssertEqual(sshKey.publicKey?.split(separator: " ").prefix(2).joined(separator: " "),
                       made.split(separator: " ").prefix(2).joined(separator: " "))
        XCTAssertEqual(read("ssh/key"), secret)
    }

    func testAHalfKeyThatCannotBeCompletedIsLeftAlone() async throws {
        try write("ssh/key.pub", "ssh-ed25519 AAAA theirs")
        let (setup, availability) = make()
        await setup.makeSSHKey()
        guard case .failed(let text)? = setup.notices[.sshKey] else { return XCTFail("expected a failure") }
        XCTAssertTrue(text.contains("move it away"), text)
        XCTAssertEqual(read("ssh/key.pub"), "ssh-ed25519 AAAA theirs")
        XCTAssertNil(read("ssh/key"))
        XCTAssertNil(sshKey.publicKey, "no box is started that Sandtrout couldn't sign in to")
        XCTAssertFalse(availability.isReady)
    }

    // MARK: - Claude

    func testTheClaudeTokenIsSavedPlainOrNotAtAll() async {
        let (setup, _) = make()
        await setup.refresh()
        var opened = 0
        setup.connectClaude { opened += 1 }
        XCTAssertEqual(opened, 1)
        XCTAssertTrue(setup.connectingClaude)
        for bad in ["", "sk-ant-oat01-x; rm -rf ~", "Store this token securely.", "sk-ant-api03-abc", "api_abc"] {
            let saved = await setup.saveClaudeToken(bad)
            XCTAssertFalse(saved, bad)
            XCTAssertFalse(secrets.has(Vault.claudeTokenService), bad)
            guard case .failed? = setup.notices[.claude] else { return XCTFail("nothing said about \(bad)") }
        }
        XCTAssertTrue(setup.connectingClaude, "the field stays for another try")
        let saved = await setup.saveClaudeToken("sk-ant-oat01-abc_DEF")
        XCTAssertTrue(saved)
        XCTAssertFalse(setup.connectingClaude)
        XCTAssertEqual(setup.row(.claude).state, CloudSettings.usesClaudeToken ? .done : .onHost)
        XCTAssertEqual(Vault.claudeOAuthToken(), "sk-ant-oat01-abc_DEF")
        await setup.remove(.claude)
        XCTAssertEqual(setup.row(.claude).state, CloudSettings.usesClaudeToken ? .optional : .onHost)
        XCTAssertNil(Vault.claudeOAuthToken())
    }

    func testTheTokenCommandRunsWithoutSandtroutsLaunchFlags() {
        XCTAssertTrue(ClaudeAdapter.wrapperScript().contains(#"[ "$1" = "setup-token" ] && exec claude "$@""#))
    }

    func testATokenANarrowPaneWrappedIsPutTogether() {
        let token = "sk-ant-oat01-" + String(repeating: "aB3_", count: 20)
        let first = token.prefix(40), second = token.dropFirst(40).prefix(40), rest = token.dropFirst(80)
        XCTAssertEqual(CloudSetup.unwrapped("\(first)\n\(second)\n\(rest)\n"), token)
        XCTAssertEqual(CloudSetup.unwrapped(token), token)
        let withText = "\(token)\n\nStore this token securely"
        XCTAssertFalse(Vault.isPlainToken(CloudSetup.unwrapped(withText)), "words copied along don't become part of it")
    }

    // MARK: - Limits

    func testLimitsSetHereAreTheOnesBoxesLiveBy() throws {
        XCTAssertEqual(BoxLimits.current, BoxLimits())
        CloudSettings.dailyDollars = try BoxLimitInput.parseDollars("$2.50", locale: Locale(identifier: "en_US")).get()
        CloudSettings.idleMinutes = try BoxLimitInput.parseIdleMinutes(" 45 ").get()
        XCTAssertEqual(BoxLimits.current, BoxLimits(idleMinutes: 45, silentMinutes: 60, dailyDollars: 2.5))
        XCTAssertEqual(try BoxLimitInput.parseDollars("1,5", locale: Locale(identifier: "de_DE")).get(), 1.5)
    }

    func testBadLimitsAreRefused() {
        for text in ["", "0", "-1", "abc", "1.2.3", "1e3", "inf", "nan", "100", "1,5"] {
            XCTAssertThrowsError(try BoxLimitInput.parseDollars(text, locale: Locale(identifier: "en_US")).get(), text)
        }
        for text in ["", "0", "4", "121", "20.5", "-20", "99999999999999999999"] {
            XCTAssertThrowsError(try BoxLimitInput.parseIdleMinutes(text).get(), text)
        }
    }

}
