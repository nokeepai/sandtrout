import SwiftUI

/// The words for where an agent runs, here or on the user's server.
enum PlaceLabel {
    /// The small label of an agent on this Mac. Only where the server is the default: elsewhere every
    /// agent without a cloud label is here, and saying so on each card is noise.
    static func mac(isAgent: Bool, isCloud: Bool, isNaib: Bool, serverIsDefault: Bool) -> String? {
        isAgent && !isCloud && !isNaib && serverIsDefault ? "Mac" : nil
    }

    /// Under the new agent form's choice: where it will run and what decided that. `picked`: the
    /// user's own choice for this one agent.
    static func explanation(_ place: AgentPlace, picked: Bool?) -> String {
        let isCloud = picked ?? place.isCloud
        let runs = isCloud ? "Runs on your server" : "Runs on this Mac"
        if let picked, picked != place.isCloud { return runs + ": your choice for this maker." }
        switch place.why {
        case .project: return runs + ": this project's setting."
        case .standard: return runs + ": your default for new makers."
        case .notReady: return runs + ": your default is your server, but none is set up."
        case .cannotGo: return runs + ": your default is your server, which only takes projects from GitHub."
        case .forced: return runs + ": TAKO_CLOUD=1 is set."
        }
    }
}

/// "Mac" on an agent's card, where a cloud agent has its own label. Follows the setting by itself.
struct MacLabel: View {
    let spec: LaunchSpec
    @AppStorage(CloudSettings.defaultKey) private var prefersServer = false
    @AppStorage(MacAgents.key) private var macIsSwitchedOn = false
    private var macIsAllowed: Bool { MacAgents.allowed(by: macIsSwitchedOn) }
    @ObservedObject private var cloud = CloudAvailability.shared

    var body: some View {
        if let text = PlaceLabel.mac(isAgent: spec.kind.isAgent, isCloud: spec.isCloud, isNaib: spec.naib == true,
                                     serverIsDefault: (prefersServer || !macIsAllowed) && cloud.hasKey) {
            Tag(text: text).help("This session runs on this Mac")
        }
    }
}

/// Settings › Your server: where new agents run, and the projects with a place of their own.
struct NewAgentsPlace: View {
    /// A server is set up.
    let isReady: Bool
    @State private var prefersServer = CloudSettings.prefersServer
    @State private var projects = CloudSettings.projectChoices
    @ObservedObject private var hookSecret = HookSecretNotice.shared
    @AppStorage(MacAgents.key) private var macIsSwitchedOn = false
    private var macIsAllowed: Bool { MacAgents.allowed(by: macIsSwitchedOn) }

    var body: some View {
        let hasServer = MacAgents.hasServer()
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.m) {
                Text("Run makers on this Mac").font(Typeface.body)
                Spacer(minLength: Space.m)
                // Without a server there is nothing to switch: it shows that they run here, and the owner's own choice stays.
                Toggle("Run makers on this Mac", isOn: hasServer ? $macIsSwitchedOn : .constant(true))
                    .labelsHidden().toggleStyle(.inkSwitch).disabled(!hasServer)
            }
            note(!hasServer ? "Always on until you connect a server."
                : macIsAllowed ? "You choose the place of each new maker. Turn this off to start them all on your server."
                : "New makers start on your server. Turn this on when it can't be used. Sandtrout never switches by itself.")
            if macIsAllowed { places }
            if let refusal = hookSecret.refusal {
                HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                    note(HookSecretRefusal.headline + " The Keychain didn't give Sandtrout its key (\(refusal.why)). Their news waits on the server.")
                    Spacer(minLength: Space.m)
                    Button("Try again") { hookSecret.tryAgain() }.buttonStyle(.secondaryAction)
                }
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .onAppear(perform: look)
        // The Run menu changes the same choices.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in look() }
    }

    private var places: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.m) {
                Text("New makers run on").font(Typeface.body)
                Spacer(minLength: Space.m)
                GlowChoice("New makers run on", selection: $prefersServer, options: [.init(false, "This Mac"), .init(true, "Your server")])
                .fixedSize()
                .disabled(CloudSettings.forced || (!isReady && !prefersServer))
                .onChange(of: prefersServer) { CloudSettings.prefersServer = prefersServer }
            }
            note(isReady ? "Projects that aren't on GitHub always run on this Mac. Running makers stay where they are."
                : "Until a server is set up, new makers run on this Mac.")
            ForEach(projects) { project in row(project) }
            note("To give a project its own place, use “Run new makers in the cloud” in the Run menu.")
        }
    }

    private func look() {
        prefersServer = CloudSettings.prefersServer
        projects = CloudSettings.projectChoices
    }

    private func row(_ project: CloudSettings.ProjectChoice) -> some View {
        HStack(spacing: Space.m) {
            Text(abbreviateHome(project.root)).font(Typeface.callout).lineLimit(1).truncationMode(.head)
            Spacer(minLength: Space.m)
            GlowChoice("Where makers of \(project.root) run", selection: choice(project),
                       options: [.init(true, "Your server"), .init(false, "This Mac"), .init(nil, "Use the default")])
            .fixedSize()
            .disabled(CloudSettings.forced)
        }
    }

    private func choice(_ project: CloudSettings.ProjectChoice) -> Binding<Bool?> {
        Binding(get: { project.isCloud }, set: { isCloud in
            if let isCloud { CloudSettings.setCloud(isCloud, projectRoot: project.root) } else { CloudSettings.useDefault(projectRoot: project.root) }
            look()
        })
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Typeface.caption).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
    }
}
