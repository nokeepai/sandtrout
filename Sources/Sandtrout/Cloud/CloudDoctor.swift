import Foundation

/// `ht doctor`'s cloud lines: from Sandtrout's own files and the Keychain's index alone, so asking
/// costs nothing, starts nothing and never raises the Keychain's "allow access" dialog.
enum CloudDoctor {
    struct Facts {
        var now = Date()
        /// By project key; nil when the file can't be read.
        var records: [String: BoxRecord]? = [:]
        var hasHost = false
        var invalidHostFile = false
        var hasSSHKey = false
        var hasClaudeToken = false
        var sharesCodex = false
        var sharesGitHub = false
        var times = StartTimes()
    }

    /// Nil while cloud isn't set up or used: nothing to report on.
    static func gather(directory: URL = CloudSessions.directory, now: Date = Date()) -> Facts? {
        var facts = Facts(now: now)
        facts.hasHost = DedicatedHost.configured(in: directory) != nil
        facts.invalidHostFile = !facts.hasHost && FileManager.default.fileExists(atPath: directory.appendingPathComponent("host.pub").path)
        let used = FileManager.default.fileExists(atPath: directory.appendingPathComponent(CloudFile.boxes).path)
        guard facts.hasHost || facts.invalidHostFile || used || CloudSettings.anyCloud else { return nil }
        facts.records = try? CloudFile.read(directory.appendingPathComponent(CloudFile.boxes), empty: [:])
        facts.times = (try? CloudFile.read(directory.appendingPathComponent(StartTimes.file), empty: StartTimes())) ?? StartTimes()
        facts.hasSSHKey = CloudSetupFacts.publicKey(for: BoxSSHKey()) != nil
        facts.hasClaudeToken = CloudSettings.usesClaudeToken && Vault.has(Vault.claudeTokenService)
        facts.sharesGitHub = CloudSettings.sharesGitHub
        facts.sharesCodex = SignInGrants().sharesAny(.codex)
        return facts
    }

    static func lines(_ facts: Facts) -> [String] {
        [setup(facts), signIns(facts)] + (facts.times.line.map { [line(true, $0)] } ?? []) + projects(facts)
    }

    private static func line(_ ok: Bool, _ text: String) -> String { (ok ? "✓ " : "! ") + "cloud: " + text }

    private static func setup(_ facts: Facts) -> String {
        var missing: [String] = []
        if !facts.hasHost { missing.append(facts.invalidHostFile ? "cannot read the saved host pin in host.pub" : "no dedicated host") }
        if !facts.hasSSHKey { missing.append("missing or invalid SSH key pair at \(abbreviateHome(CloudTransport.keyPath))") }
        guard missing.isEmpty else { return line(false, missing.joined(separator: ", ") + ". " + CloudSettings.setupHint) }
        return line(true, "dedicated host and SSH key configured")
    }

    private static func signIns(_ facts: Facts) -> String {
        let claude = facts.hasClaudeToken ? "shared Claude token" : "Claude signs in on the VM"
        let codex = facts.sharesCodex ? "short-lived Codex token" : "Codex sign-in kept separate"
        let github = facts.sharesGitHub ? "GitHub sharing enabled" : "GitHub sharing off"
        return line(true, [claude, codex, github].joined(separator: ", "))
    }

    private static func projects(_ facts: Facts) -> [String] {
        guard let records = facts.records else { return [line(false, "Sandtrout couldn't read boxes.json. Check the local project records")] }
        return records.values.sorted { $0.boxID < $1.boxID }.compactMap { record in
            guard let work = record.work, !work.isEmpty else { return nil }
            let age = facts.now.timeIntervalSince(work.checkedAt)
            let when = age >= 86_400 ? " (last checked \(Int(age / 86_400))d ago)" : ""
            return line(true, "\(record.boxID) holds \(work.summary)\(when)")
        }
    }
}
