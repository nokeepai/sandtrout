import Network
import SwiftUI

/// Sandtrout Link's surfaces, kept quiet: Settings › Sandtrout Link (the switch, the name, Nearby and Paired),
/// the pairing code card, and in Naib's header a chip that opens the conversation and the
/// messages waiting for the user's Send, Edit or Deny.

/// Settings › Sandtrout Link.
struct LinkSettings: View {
    @ObservedObject var link: SandtroutLink
    @State private var name = ""
    @FocusState private var isNaming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            HStack(alignment: .firstTextBaseline, spacing: Space.l) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("Let friends on this network find you").font(Typeface.headline)
                    Text("Friends on the same Wi-Fi can pair with you. Then your Naibs can message and ask each other, while both Sandtrouts are open. Nothing leaves this network.")
                        .font(Typeface.caption).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Space.m)
                Toggle("Sandtrout Link: let friends on this network find you",
                       isOn: Binding(get: { link.settings.enabled }, set: { link.setEnabled($0) }))
                    .labelsHidden().toggleStyle(.inkSwitch)
            }
            HStack(spacing: Space.s) {
                Text("Shown as").font(Typeface.callout).foregroundStyle(Tone.muted)
                TextField(link.displayName, text: $name)
                    .textFieldStyle(.plain).font(Typeface.body)
                    .focused($isNaming)
                    .padding(.horizontal, Space.m)
                    .frame(width: 200, height: Size.button)
                    .fieldWell(focused: isNaming)
                    .onSubmit { link.setName(name) }
                Text(link.identity.fingerprint.prefix(8)).font(Typeface.codeSmall).foregroundStyle(Tone.faint)
                    .help("This Sandtrout's key fingerprint")
                Spacer(minLength: 0)
            }
            if let pairing = link.pairing {
                LinkPairingCard(pairing: pairing, confirm: link.confirmPairing, cancel: link.cancelPairing)
            }
            if link.settings.enabled {
                peerSections
            }
            Text("To message a friend, tell Naib the words: “tell Alex: back in 10”. That goes out at once. Anything Naib writes itself waits until you press Send.")
                .font(Typeface.caption).foregroundStyle(Tone.faint).fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.xl)
        .onAppear { name = link.settings.name ?? "" }
    }

    @ViewBuilder private var peerSections: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Paired") { if link.status != "On" { Text(link.status) } }
            if link.peers.isEmpty {
                Text("No one yet. Pair with a friend under Nearby.").font(Typeface.callout).foregroundStyle(Tone.faint)
            }
            ForEach(link.peers) { peer in
                LinkPeerRow(name: peer.name, detail: link.isOnline(peer) ? "Online" : "Offline", online: link.isOnline(peer)) {
                    Button("Unpair") { link.unpair(peer) }
                }
            }
        }
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Nearby") { if !link.discovery.isEmpty { Text(link.discovery) } }
            let strangers = link.nearby.filter { near in !link.peers.contains { $0.fingerprint == near.fingerprint } }
            if strangers.isEmpty {
                Text("Looking for friends… They need Sandtrout open with Link turned on.").font(Typeface.callout).foregroundStyle(Tone.faint)
            }
            ForEach(strangers) { near in
                LinkPeerRow(name: near.name, detail: String(near.fingerprint.prefix(8)), online: true) {
                    Button("Pair") { link.pair(with: near) }.disabled(link.isPairingBusy)
                }
            }
        }
    }
}

private struct LinkPeerRow<Action: View>: View {
    let name: String
    let detail: String
    let online: Bool
    @ViewBuilder var action: () -> Action

    var body: some View {
        HStack(spacing: Space.s) {
            Circle().fill(online ? Palette.running : Tone.faint).frame(width: Size.statusDot, height: Size.statusDot)
            Text(name).font(Typeface.body).foregroundStyle(Tone.text)
            Text(detail).font(Typeface.caption).foregroundStyle(Tone.faint)
            Spacer(minLength: Space.s)
            action().buttonStyle(.secondaryAction)
        }
        .padding(.leading, Space.m).padding(.trailing, Space.s)
        .frame(minHeight: Size.titlebar)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }
}

/// Both people see the same code; each confirms it matches the other screen.
struct LinkPairingCard: View {
    let pairing: SandtroutLink.Pairing
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(title).font(Typeface.headline).foregroundStyle(Tone.text)
            if let code = pairing.code {
                Text(LinkPairingCode.display(code))
                    .font(Typeface.codeDisplay)
                    .foregroundStyle(Tone.text)
                    .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
            }
            Text(detail).font(Typeface.caption).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                if pairing.phase == .comparing {
                    Button("Confirm", action: confirm).buttonStyle(.primaryAction)
                }
                if pairing.phase != .paired {
                    Button(isFailed ? "Dismiss" : "Cancel", action: cancel).buttonStyle(.secondaryAction)
                }
            }
        }
        .padding(Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        // Only while the user has a code to compare does the card wait for them.
        .needsYou(pairing.phase == .comparing)
    }

    private var isFailed: Bool { if case .failed = pairing.phase { return true } else { return false } }

    private var title: String {
        switch pairing.phase {
        case .connecting: return pairing.incoming ? "\(pairing.name) wants to pair" : "Asking \(pairing.name)…"
        case .comparing: return pairing.incoming ? "\(pairing.name) wants to pair" : "Pair with \(pairing.name)"
        case .waitingForPeer: return "Waiting for \(pairing.name) to confirm"
        case .paired: return "Paired with \(pairing.name)"
        case .failed: return "Pairing with \(pairing.name) didn't finish"
        }
    }

    private var detail: String {
        switch pairing.phase {
        case .connecting: return "Connecting…"
        case .comparing: return "Confirm only if \(pairing.name)'s screen shows the same code. If the code is different, someone else answered: cancel."
        case .waitingForPeer: return "You confirmed. You are paired as soon as they confirm too."
        case .paired: return "Your Naibs can now message each other while both Sandtrouts are open."
        case .failed(let why): return why
        }
    }
}

/// A message Naib wrote, waiting for the user: the exact text, to whom, and Send / Edit / Deny.
struct LinkApprovalCard: View {
    let approval: LinkApproval
    let send: (String?) -> Void
    let deny: () -> Void
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.xs) {
                Image(systemName: "arrow.up.right").foregroundStyle(Palette.attention)
                Text("Naib wants to \(verb) \(approval.peer.name)").font(Typeface.callout.weight(.semibold)).foregroundStyle(Tone.text)
                Spacer(minLength: 0)
                Tag(text: approval.message.kind.rawValue, tint: Palette.attention)
            }
            if editing {
                TextEditor(text: $draft)
                    .font(Typeface.body)
                    .scrollContentBackground(.hidden)
                    .padding(Space.xs)
                    .frame(minHeight: 60, maxHeight: 140)
                    .well()
            } else {
                Text(approval.message.text ?? "")
                    .font(Typeface.body).foregroundStyle(Tone.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Space.s) {
                Button("Send") { send(editing ? draft : nil) }.buttonStyle(.primaryAction)
                if !editing {
                    Button("Edit") { draft = approval.message.text ?? ""; editing = true }.buttonStyle(.secondaryAction)
                }
                Button("Deny", action: deny).buttonStyle(.secondaryAction)
            }
        }
        .padding(Space.l)
        .needsYou(true)
    }

    private var verb: String {
        switch approval.message.kind {
        case .ask: return "ask"
        case .answer: return "answer"
        default: return "message"
        }
    }
}

/// "Link 2" in Naib's header while there's something to see: messages, approvals, a pairing.
struct LinkChip: View {
    @ObservedObject var link: SandtroutLink
    let store: SessionStore
    @State private var showsPanel = false

    var body: some View {
        if link.settings.enabled, !link.inbox.isEmpty || !link.approvals.isEmpty || link.pairing != nil {
            let waiting = link.approvals.count + (link.pairing?.phase == .comparing ? 1 : 0)
            Button { showsPanel.toggle() } label: {
                NaibChipLabel(symbol: "antenna.radiowaves.left.and.right", text: waiting > 0 ? "Link \(waiting)" : "Link", isLit: waiting > 0, isOpen: showsPanel)
            }
            .buttonStyle(NaibPressStyle(radius: Size.button / 2))
            .help(waiting > 0 ? "Sandtrout Link: \(waiting) waiting for you" : "Sandtrout Link: messages with friends' Naibs")
            .accessibilityLabel(waiting > 0 ? "Sandtrout Link, \(waiting) waiting for you" : "Sandtrout Link messages")
            .popover(isPresented: $showsPanel, arrowEdge: .bottom) {
                LinkPanel(link: link, send: { store.approveLink($0, text: $1) }, deny: { store.denyLink($0) })
            }
            // A new message to approve opens the panel: Naib is waiting on the user.
            .onChange(of: link.approvals.count) { old, new in if new > old { showsPanel = true } }
        }
    }
}

/// The chip's popover: what waits for the user, then the conversation.
struct LinkPanel: View {
    @ObservedObject var link: SandtroutLink
    /// Send an approval (with edited text); nil back means it's on its way.
    let send: (String, String?) -> String?
    let deny: (String) -> Void
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Sandtrout Link").font(Typeface.title).foregroundStyle(Tone.text)
            if let pairing = link.pairing {
                LinkPairingCard(pairing: pairing, confirm: link.confirmPairing, cancel: link.cancelPairing)
            }
            ForEach(link.approvals) { approval in
                LinkApprovalCard(approval: approval, send: { error = send(approval.id, $0) }, deny: { deny(approval.id) })
            }
            if let error {
                Text(error).font(Typeface.caption).foregroundStyle(Palette.failed)
            }
            if !link.inbox.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.m) {
                        ForEach(link.inbox.reversed()) { LinkMessageRow(item: $0) }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(Space.l)
        .frame(width: 380)
        .background(Tone.deep)
    }
}

private struct LinkMessageRow: View {
    let item: LinkInboxItem

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            HStack(spacing: Space.xs) {
                Image(systemName: item.incoming ? "arrow.down.left" : "arrow.up.right")
                Text(item.incoming ? item.peerName : "To \(item.peerName)").fontWeight(.semibold)
                Text(phrase)
                Spacer(minLength: 0)
                Text(item.at, style: .time)
            }
            .font(Typeface.caption)
            .foregroundStyle(Tone.muted)
            Text(item.text).font(Typeface.callout).foregroundStyle(Tone.text)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var phrase: String {
        switch item.kind {
        case .ask: return item.incoming ? "asks" : "asked"
        case .answer: return item.incoming ? "answered" : "answer"
        default: return ""
        }
    }
}
