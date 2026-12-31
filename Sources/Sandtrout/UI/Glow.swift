import AppKit
import CoreImage
import SwiftUI

// Liquid Glow's shared pieces: painted glass, the light around work, a gauge that fills. All of it
// is still paint. Nothing here blurs live or animates while idle, so a dozen on screen cost nothing.

/// The house spectrum: peach, lemon, mint, sky, lilac. Only for "an agent is working here", and to
/// tell the parts of a chart apart.
enum Spectrum {
    static let peach = Color(nsColor: Ink.pair(night: 0xF2B49A, day: 0xE79C7E))
    static let lemon = Color(nsColor: Ink.pair(night: 0xECD27A, day: 0xD9B544))
    static let mint = Color(nsColor: Ink.pair(night: 0x9FD6B8, day: 0x79BE99))
    static let sky = Color(nsColor: Ink.pair(night: 0x98C4EA, day: 0x72A9DA))
    static let lilac = Color(nsColor: Ink.pair(night: 0xBFAEE6, day: 0xA48FD8))
    static let all = [peach, lemon, mint, sky, lilac]
    static let line = LinearGradient(colors: all, startPoint: .topLeading, endPoint: .bottomTrailing)

    /// A steady colour for the nth part of a chart.
    static func part(_ index: Int) -> Color { all[index % all.count] }
}

/// The thin light on a pane of glass, a little brighter at the top left. Without a colour: colour says something.
struct GlassEdge<S: InsettableShape>: View {
    let shape: S
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let night = scheme == .dark
        shape.strokeBorder(LinearGradient(colors: [
            .white.opacity(night ? 0.16 : 0.8), Tone.hairline,
        ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: Size.hairline)
        .allowsHitTesting(false)
    }
}

extension View {
    /// A pane of glass on the water: a section or card of a place. It is painted, so it scrolls and
    /// resizes freely. What floats over other content takes `floatingSurface`.
    func glass(_ radius: CGFloat = Radius.pane) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background {
            shape.fill(Tone.deep.opacity(0.8)).overlay(GlassEdge(shape: shape))
        }
    }

    /// The light around work: a thin spectrum line while `on`. Agents at work only. The halo is for the one
    /// tile with the keyboard and for the map.
    func liveRing(_ on: Bool, radius: CGFloat = Radius.row) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return overlay { if on { shape.strokeBorder(Spectrum.line.opacity(0.75), lineWidth: Size.hairline).allowsHitTesting(false) } }
    }

    /// The card or row that waits for the user: an amber edge on a quiet card. Its words and its button are amber
    /// already, and amber on amber is hard to read.
    func needsYou(_ on: Bool, radius: CGFloat = Radius.row) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background { if on { shape.fill(Tone.surface) } }
            .overlay { if on { shape.strokeBorder(Palette.accent.opacity(0.6), lineWidth: Size.hairline).allowsHitTesting(false) } }
    }

    /// A sunken text field or picker.
    func well(_ radius: CGFloat = Radius.row) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Tone.well, in: shape).overlay(CapsuleEdge(radius: radius).ink(Tone.hairline))
    }

    /// A sunken field that shows where the keyboard is: a plain field draws no focus of its own.
    func fieldWell(focused: Bool) -> some View {
        well().overlay(CapsuleEdge(radius: Radius.row).ink(focused ? Tone.focus : .clear))
    }
}

/// The halo behind a live ring: one picture, blurred once, stretched to every size by the layer that shows it.
enum GlowHalo {
    /// How far the light reaches past the edge.
    static let reach: CGFloat = 26
    static let cap: CGFloat = 62

    static let picture = drawn(side: 160, reach: reach, radius: Radius.pane)

    private static func drawn(side: CGFloat, reach: CGFloat, radius: CGFloat) -> NSImage {
        let size = NSSize(width: side, height: side)
        let sharp = NSImage(size: size, flipped: false) { bounds in
            let box = bounds.insetBy(dx: reach, dy: reach)
            let hues: [NSColor] = [0xF2B49A, 0xECD27A, 0x9FD6B8, 0x98C4EA, 0xBFAEE6].map { Ink.pair(night: $0, day: $0, 0.25) }
            NSGradient(colors: hues)?.draw(in: NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius), angle: -20)
            return true
        }
        guard let tiff = sharp.tiffRepresentation, let input = CIImage(data: tiff) else { return sharp }
        let soft = input.applyingGaussianBlur(sigma: Double(reach) / 2.4 * Double(input.extent.width / side)).cropped(to: input.extent)
        guard let image = CIContext().createCGImage(soft, from: input.extent) else { return sharp }
        return NSImage(cgImage: image, size: size)
    }
}

/// How much of the processor, memory or disk is in use: the figure, and a thin line for the share.
struct Vessel: View {
    let title: String
    let value: String
    var unit = ""
    let detail: String
    /// Nil while it is not known: the line stays empty.
    let fraction: Double?
    /// From here on the line turns amber. It is the only colour here, so it says something.
    var warning = 0.9

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).font(Typeface.callout).foregroundStyle(Tone.muted)
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                Text(value).font(Typeface.display).monospacedDigit().tracking(-0.8)
                Text(unit).font(Typeface.callout.weight(.medium))
                Spacer(minLength: Space.xs)
                Text(detail).font(Typeface.callout).foregroundStyle(Tone.muted)
            }
            .foregroundStyle(Tone.text)
            Meter(fraction: min(max(fraction ?? 0, 0), 1), warning: warning)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(Radius.panel)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(value) \(unit), \(detail)")
    }
}

/// The top of a place or a large sheet: a large light title, one plain sentence, its actions.
struct PlaceHeader<Actions: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: Space.s) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).font(Typeface.display).tracking(-0.8).foregroundStyle(Tone.text).accessibilityAddTraits(.isHeader)
                if let detail { Text(detail).font(Typeface.body).foregroundStyle(Tone.muted) }
            }
            .lineLimit(1)
            Spacer(minLength: Space.m)
            actions()
        }
    }
}

/// A word on a tinted capsule: "Needs you", "2 failed". The words carry the meaning, not the colour.
struct StatePill: View {
    let text: String
    var tint: Color = Palette.attention

    var body: some View {
        Text(text).font(Typeface.caption.weight(.medium)).foregroundStyle(tint).lineLimit(1).fixedSize()
            .padding(.horizontal, Space.s + Space.xxs).padding(.vertical, Space.xs)
            .background(tint.opacity(0.16), in: Capsule())
    }
}
