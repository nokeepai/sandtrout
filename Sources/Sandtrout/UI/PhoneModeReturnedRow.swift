import SwiftUI

/// Phone Mode came back on by itself after a restart: said in full above the agents, with the one
/// click that ends it, since the user may be at the Mac again.
struct PhoneModeReturnedRow: View {
    let since: Date
    let turnOff: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Phone Mode is still on, as it was when Sandtrout closed (since \(since.formatted(date: .omitted, time: .shortened))). Makers ask Naib, not you.")
                .font(Typeface.callout)
                .foregroundStyle(Tone.text)
                .fixedSize(horizontal: false, vertical: true)
            Button("Turn off", action: turnOff).buttonStyle(.secondaryAction)
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .needsYou(true)
    }
}
