import SwiftUI

/// The outline shows the local policy. The phone connection is managed by the CLI.
struct PhoneModeButton: View {
    @ObservedObject var store: SessionStore
    @State private var hovering = false
    @State private var showing = false

    var body: some View {
        let on = store.isPhoneModeOn
        Button {
            if on { showing.toggle() } else { store.startPhoneMode(); showing = store.isPhoneModeOn }
        } label: {
            Image(systemName: "iphone")
                .font(Typeface.caption.weight(.semibold))
                .foregroundStyle(on ? Palette.attention : hovering ? Tone.text : Tone.muted)
                .frame(width: Size.iconButton, height: Size.iconButton)
                .background(on ? Palette.attentionWash : hovering ? Tone.raised : .clear, in: Circle())
                .overlay { if on { Circle().strokeBorder(Palette.attention, lineWidth: Size.hairline * 2) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(on ? "Phone Mode is on. Click for details or to turn it off."
                 : "Turn on Phone Mode, to answer Naib from your phone. It requests Remote Control for Naib; Sandtrout then allows routine requests and sends other decisions to Naib.")
        .accessibilityLabel("Phone Mode")
        .accessibilityValue(on ? "On" : "Off")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            if let since = store.phoneModeSince {
                PhoneModePopover(since: since, naib: store.naib) {
                    showing = false
                    store.setPhoneMode(false)
                }
            }
        }
        .onChange(of: on) { _, enabled in if !enabled { showing = false } }
    }
}

/// Tied to the original terminal and request. Switching tabs during a retry
/// must not give another conversation the confirmation.
struct PhoneHandoffAction: View {
    @ObservedObject var session: TerminalSession
    var forMode = false
    @State private var confirming: PhoneHandoff?

    private var status: PhoneHandoff.Phase? { session.isExitedProcess ? .unavailable : session.phoneHandoff?.phase }
    private var confirmAgain: Bool { status == .interrupted || status == .submitted }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let status {
                Text(status.description)
                    .font(Typeface.caption)
                    .foregroundStyle(status == .interrupted || status == .unavailable ? Palette.attention : Tone.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Space.s)
            }
            if status?.inFlight == true {
                ActionRow(symbol: "xmark.circle", title: "Cancel phone request") { session.cancelPhoneHandoff() }
            } else if !session.isExitedProcess {
                ActionRow(symbol: "iphone", title: confirmAgain ? "Request again…" : "Continue on phone") {
                    if confirmAgain { confirming = session.phoneHandoff }
                    else { session.openRemoteControl(forMode: forMode) }
                }
                .help("Ask Claude to open Remote Control for @\(session.label)")
            }
        }
        .confirmationDialog("Request Remote Control for @\(session.label) again?", isPresented: Binding(
            get: { confirming != nil && confirming == session.phoneHandoff },
            set: { if !$0 { confirming = nil } }
        ), titleVisibility: .visible, presenting: confirming) { request in
            Button("Request again") {
                guard request == session.phoneHandoff else { return }
                session.openRemoteControl(forMode: forMode, retry: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Check the terminal and Claude on your phone first. Sandtrout can’t verify the phone connection.")
        }
    }
}

struct PhoneModePopover: View {
    let since: Date
    var naib: TerminalSession? = nil
    let turnOff: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Label("Phone Mode is on", systemImage: "iphone")
                .font(Typeface.headline).foregroundStyle(Tone.text)
            Text(Self.detail(since: since))
                .font(Typeface.callout)
                .foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let naib, !naib.isExitedProcess {
                PhoneHandoffAction(session: naib, forMode: true)
                    .id(naib.id)
                    .padding(.horizontal, -Space.s)
            } else {
                Text("Waiting for Naib. Check Claude on your phone before leaving.")
                    .font(Typeface.caption).foregroundStyle(Palette.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer(minLength: 0)
                Button("Turn off", action: turnOff)
                    .buttonStyle(.primaryAction)
                    .fixedSize()
                    .help("Makers ask you again, not Naib. This doesn't end a Remote Control connection that is already open: Claude manages that.")
            }
        }
        .padding(Space.l)
        .frame(width: 300)
    }

    static func detail(since: Date) -> String {
        "On since \(since.formatted(date: .omitted, time: .shortened)). Sandtrout allows routine requests and sends other decisions to Naib."
    }
}
