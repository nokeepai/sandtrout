import SwiftUI

/// After a restart: which agents the quit cut off, with the one action that continues them. Sandtrout
/// never does it by itself, since the user may have quit to stop them.
struct InterruptedRow: View {
    let labels: [String]
    let resume: () -> Void
    let dismiss: () -> Void

    private var message: String {
        labels.count == 1 ? "@\(labels[0]) was cut off in the middle of its work."
            : "\(labels.count) makers were cut off in the middle of their work."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(message)
                .font(Typeface.callout)
                .foregroundStyle(Tone.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                Button(labels.count == 1 ? "Continue" : "Continue all", action: resume).buttonStyle(.primaryAction)
                Button("Not now", action: dismiss).buttonStyle(.secondaryAction)
            }
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .needsYou(true)
        .help(labels.map { "@" + $0 }.joined(separator: ", "))
    }
}
