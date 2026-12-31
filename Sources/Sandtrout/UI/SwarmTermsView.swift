import SwiftUI

/// The numbers under a question about cloud helpers: what a yes will cover. They start at what
/// was asked for, and only the user moves them.
struct SwarmTermsView: View {
    let offer: SwarmOffer
    @State private var terms: SwarmTerms

    init(offer: SwarmOffer) {
        self.offer = offer
        _terms = State(initialValue: offer.terms)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            row("Helpers", "\(terms.helpers)") {
                Stepper("Helpers", value: $terms.helpers, in: 1...SwarmTerms.mostHelpers)
            }
            if offer.mostBoxes > 1 {
                row("Boxes at most", "\(terms.boxes)") {
                    Stepper("Boxes at most", value: $terms.boxes, in: 1...offer.mostBoxes)
                }
            }
        }
        .font(Typeface.body)
        .onChange(of: terms) { offer.terms = terms }
    }

    private func row(_ name: String, _ value: String, @ViewBuilder stepper: () -> some View) -> some View {
        HStack(spacing: Space.s) {
            Text(name)
            Spacer(minLength: Space.l)
            Text(value).monospacedDigit()
            stepper().labelsHidden()
        }
        .accessibilityElement(children: .contain)
    }
}
