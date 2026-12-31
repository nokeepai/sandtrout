import AppKit
import SwiftUI

/// A port of a server that the owner opened on this Mac.
struct OpenTunnel: Identifiable, Equatable {
    var port: BoxPort
    /// This Mac's port; nil while the tunnel waits for the server, after a sleep or a dropped link.
    var local: Int?
    var project: String
    var agents: [UUID]

    var id: BoxPort { port }
}

/// All of them, whichever way they go.
@MainActor
final class TunnelList: ObservableObject {
    static let shared = TunnelList()

    @Published private var boxes: [String: [OpenTunnel]] = [:]

    var tunnels: [OpenTunnel] {
        boxes.values.flatMap { $0 }.sorted { ($0.project, $0.port.remote, $0.port.box) < ($1.project, $1.port.remote, $1.port.box) }
    }

    func set(_ tunnels: [OpenTunnel], box: String) {
        if boxes[box] ?? [] != tunnels { boxes[box] = tunnels.isEmpty ? nil : tunnels }
    }
}

/// The open tunnels as a pane of the Servers page.
struct TunnelsPane: View {
    @ObservedObject private var list = TunnelList.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                Text("Open tunnels").font(Typeface.title).foregroundStyle(Tone.text)
                Spacer(minLength: Space.m)
                Text(String(list.tunnels.count)).font(Typeface.callout.monospacedDigit()).foregroundStyle(Tone.muted)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            TunnelsView()
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(Radius.panel)
    }
}

/// The open tunnels: whose each is, open, copy the link, close.
struct TunnelsView: View {
    @ObservedObject private var list = TunnelList.shared

    var body: some View {
        if list.tunnels.isEmpty {
            VStack(spacing: Space.xs) {
                Text("No open tunnels").font(Typeface.headline).foregroundStyle(Tone.text)
                Text("Click a localhost link of a maker on your server, or a port on its card. Its page opens here.")
                    .font(Typeface.callout).foregroundStyle(Tone.muted).multilineTextAlignment(.center)
            }
            .padding(Space.s)
            .frame(maxWidth: .infinity)
        } else {
            VStack(alignment: .leading, spacing: Space.m) {
                ForEach(list.tunnels) { TunnelRow(tunnel: $0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct TunnelRow: View {
    let tunnel: OpenTunnel

    private var server: DevServer? { tunnel.local.map(DevServer.init(port:)) }

    private var owner: String {
        let sessions = TerminalSessionFactory.store?.sessions ?? []
        let names = tunnel.agents.compactMap { id in sessions.first { $0.id == id }.map { "@" + $0.label } }
        return ([tunnel.project] + names).filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: Space.s) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(server?.label ?? tunnel.port.label).font(Typeface.code).foregroundStyle(Tone.text)
                Text(owner).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(1)
                if server == nil {
                    Text("Waiting for the server. It opens again by itself.").font(Typeface.caption).foregroundStyle(Palette.attention)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: Space.s)
            if let server {
                Button("Open") { server.openOutside() }.help(server.help)
                Button("Copy link") { copy(server) }
            }
            Button("Close") { tunnel.port.close() }.help("The dev server on your server goes on")
        }
        .buttonStyle(.secondaryAction)
    }

    private func copy(_ server: DevServer) {
        guard let link = server.url?.absoluteString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
    }
}
