import AppKit
import GhosttyKit
import SwiftUI

// The design system. Every size, space, radius, color and motion in the interface comes from
// here; `scripts/lint-design.sh` fails the build check on raw values anywhere else.
//
// Liquid Glow:
// - Warm glass panels float on slow water. The spectrum only ever means "an agent is working
//   here" (`liveRing`); amber only ever means "this needs you" or the view's one main action.
// - Hierarchy comes from size and space, then weight. Large light titles, quiet labels.
// - A 4-point grid. Concentric corners: controls, rows, panes, panels. Buttons are capsules.
// - `surface` and `raised` are washes that sit on glass. What must hide what is under it takes
//   `Tone.deep` or `.glass()`.
// - Colours resolve by appearance (day, night). A layer takes `color.cg(in:)`, never `.cgColor`.
// - One motion curve, and none at all with Reduce Motion. Nothing animates while idle.

// MARK: - Type

enum Typeface {
    /// Geist, bundled in Resources/Fonts. An unknown family falls back to the system font.
    private static func geist(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        Font.custom("Geist", fixedSize: size).weight(weight)
    }

    /// The one big number of a gauge.
    static let figure = geist(40, .light)
    /// A place's or large sheet's title (Servers, Scheduled Tasks). Give it `.tracking(-0.8)`.
    static let display = geist(26)
    /// Empty states, small sheets, a panel's section title.
    static let title = geist(17, .medium)
    /// Names: a session's label, a section's subject.
    static let headline = geist(13.5, .medium)
    /// Running text and controls.
    static let body = geist(13)
    /// Secondary lines under a headline.
    static let callout = geist(12.5)
    /// Metadata, section headers, help text.
    static let caption = geist(11.5)
    /// Badges, key caps, counts.
    static let micro = geist(10.5, .medium)

    /// Code, commands, paths, diffs.
    static let code = Font.system(size: 12, design: .monospaced)
    static let codeSmall = Font.system(size: 11, design: .monospaced)
    /// A short code two people read aloud and compare, like Sandtrout Link's pairing code.
    static let codeDisplay = Font.system(size: 28, weight: .semibold, design: .monospaced)

    static let codeNS = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let codeSmallNS = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    /// Rows of the glass menu, as `body` medium.
    static let bodyNS = NSFont(name: "Geist-Medium", size: 13) ?? .systemFont(ofSize: 13, weight: .medium)
    /// AppKit controls in window chrome (a detached tile's titlebar), as `callout` medium.
    static let controlNS = NSFont(name: "Geist-Medium", size: 12) ?? .systemFont(ofSize: 12, weight: .medium)
}

// MARK: - Space and shape

enum Space {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

enum Radius {
    /// Key caps, chips, small controls.
    static let control: CGFloat = 7
    /// Rows, fields, cards, bubbles.
    static let row: CGFloat = 13
    /// Tiles, panels, popovers.
    static let pane: CGFloat = 18
    /// The window's floating panels (sidebar, inspector) and sheets.
    static let panel: CGFloat = 22
    /// The rounded ends of a thin rule (a divider's hover line).
    static let line: CGFloat = 1
}

enum Size {
    /// Tile headers and the canvas strip.
    static let barHeight: CGFloat = 36
    /// Icon-only buttons.
    static let iconButton: CGFloat = 26
    /// Capsule buttons.
    static let button: CGFloat = 30
    /// The space around the window's floating panels.
    static let inset: CGFloat = 8
    static let statusDot: CGFloat = 7
    static let avatar: CGFloat = 22
    /// An agent's logo, sized to sit on a name's line.
    static let mark: CGFloat = 16
    /// The fixed square a state glyph sits in, so rows align whatever the state.
    static let stateGlyph: CGFloat = 12
    static let hairline: CGFloat = 1
    /// The window's titlebar band (there is no toolbar): the traffic lights sit in it.
    static let titlebar: CGFloat = 36
    /// How far the traffic lights reach into that band from the window's leading edge.
    static let trafficLights: CGFloat = 84
    /// Pop-up menus in a form (New Session's Folder and Permissions): one width, so they line up.
    static let picker: CGFloat = 260
}

// MARK: - Color

/// Warm layers, darkest at the back by night and lightest by day. AppKit colors; each resolves by
/// the appearance it is drawn in.
enum Ink {
    private static func rgb(_ hex: UInt32, _ alpha: CGFloat) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }

    static func pair(night: UInt32, day: UInt32, _ nightAlpha: CGFloat = 1, _ dayAlpha: CGFloat? = nil) -> NSColor {
        let (dark, light) = (rgb(night, nightAlpha), rgb(day, dayAlpha ?? nightAlpha))
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? light : dark }
    }

    /// The window's base, under the water.
    static let floor = pair(night: 0x1C1714, day: 0xEFE8DF)
    /// Solid paper: sheets and anything that must hide what is under it.
    static let deep = pair(night: 0x28211C, day: 0xF8F3EC)
    /// A wash on glass or paper: fields, cards, soft buttons.
    static let surface = pair(night: 0xF3ECE2, day: 0x1A1714, 0.07, 0.05)
    /// A stronger wash: hover and selection.
    static let raised = pair(night: 0xF3ECE2, day: 0x1A1714, 0.13, 0.10)
    /// A sunken field: text inputs, tracks, the timeline's lanes.
    static let well = pair(night: 0x0C0907, day: 0xFFFFFF, 0.42, 0.62)
    static let hairline = pair(night: 0xF3ECE2, day: 0x1A1714, 0.10, 0.11)
    /// The see-through Night theme's chrome: near-black. Sidebar, inspector and canvas all take
    /// it, so they read as one sheet; tile headers sit on the canvas and show it.
    static let night = NSColor(srgbRed: 0.031, green: 0.031, blue: 0.031, alpha: 0.72)
    static let text = pair(night: 0xF3ECE2, day: 0x1A1714)
    static let muted = pair(night: 0xB3A797, day: 0x5C544C)
    static let faint = pair(night: 0x998C7D, day: 0x6F665C)
    /// Amber: the fill of the one primary action in view. Never text (that is `attention`), and
    /// never focus or selection.
    static let accent = pair(night: 0xE3A44A, day: 0xE3A44A)
    /// Text and symbols on an amber fill.
    static let onAccent = pair(night: 0x2B2114, day: 0x2B2114)
    /// Where focus is: the focused tile, drop targets, a split being dragged.
    static let focus = pair(night: 0xF3ECE2, day: 0x1A1714, 0.42)
    /// Work in progress: `Palette.working` for AppKit layers (the spinner).
    static let working = pair(night: 0x8FB9EA, day: 0x2A5F9F)
    /// Something needs you.
    static let attention = pair(night: 0xF0BB6C, day: 0x85490A)
    static let failed = pair(night: 0xF29481, day: 0xAB3A28)
    static let running = pair(night: 0xA8CB8C, day: 0x44622E)
    /// Drop shadows under lifted surfaces.
    static let shadow = pair(night: 0x000000, day: 0x3A2208)
}

extension NSColor {
    /// The colour a layer needs, resolved for the appearance of the view that owns it.
    @MainActor func cg(in view: NSView) -> CGColor { cg(view.effectiveAppearance) }

    func cg(_ appearance: NSAppearance) -> CGColor {
        var resolved = cgColor
        appearance.performAsCurrentDrawingAppearance { resolved = self.cgColor }
        return resolved
    }
}

/// The same layers for SwiftUI.
enum Tone {
    static let floor = Color(nsColor: Ink.floor)
    static let deep = Color(nsColor: Ink.deep)
    static let surface = Color(nsColor: Ink.surface)
    static let raised = Color(nsColor: Ink.raised)
    static let well = Color(nsColor: Ink.well)
    static let hairline = Color(nsColor: Ink.hairline)
    static let text = Color(nsColor: Ink.text)
    static let muted = Color(nsColor: Ink.muted)
    static let faint = Color(nsColor: Ink.faint)
    static let focus = Color(nsColor: Ink.focus)
    static let onAccent = Color(nsColor: Ink.onAccent)
    static let shadow = Color(nsColor: Ink.shadow)
}

/// Meaning. These are the only saturated colors in the app.
enum Palette {
    static let accent = Color(nsColor: Ink.accent)
    /// An agent at work: calm enough to sit on many rows at once.
    static let working = Color(nsColor: Ink.working)
    /// Something needs you: amber text. A card that needs you takes `needsYou`; the wash is for small marks.
    static let attention = Color(nsColor: Ink.attention)
    static let failed = Color(nsColor: Ink.failed)
    /// Live servers, passing tests, added lines.
    static let running = Color(nsColor: Ink.running)
    static let attentionWash = Color(nsColor: Ink.pair(night: 0xE3A44A, day: 0xE3A44A, 0.16, 0.26))
    static let idle = Tone.faint
    /// Which agent it is: used only on the agent's own mark. Claude's coral, and OpenAI's mark in
    /// the text color, as each company draws it.
    static let claude = Color(nsColor: NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1))
    static var codex: Color { Tone.text }
    /// Antigravity's mark in Google's blue.
    static let agy = Color(nsColor: NSColor(srgbRed: 0.259, green: 0.522, blue: 0.957, alpha: 1))

    static func status(_ state: AgentState) -> Color {
        switch state {
        case .working, .starting: return working
        case .needsInput: return attention
        case .failed: return failed
        case .running: return running
        case .idle: return idle
        case .exited: return Tone.faint.opacity(0.5)
        }
    }
}

/// The window's looks. The layout is the same in all; only colours, opacity, the water and how the
/// window goes full screen differ.
enum WindowTheme: String, CaseIterable {
    /// Liquid Glow: glass panels on slow water, by night or by day.
    case glow
    case day
    /// Near-black chrome the desktop shows faintly through (with Ghostty's own `background-blur`
    /// if the user set one); full screen in place.
    case night
    /// Opaque warm panels, no water.
    case original

    static let defaultsKey = "windowTheme"

    var title: String {
        switch self {
        case .glow: return "Glow"
        case .day: return "Glow by Day"
        case .night: return "Night"
        case .original: return "Original"
        }
    }

    /// See-through window, full screen in place (native full screen would put it on a black Space).
    var isTranslucent: Bool { self == .night }
    var showsWater: Bool { self == .glow || self == .day }
    var isDay: Bool { self == .day }
    /// Space around the window's floating panes.
    var inset: CGFloat { showsWater ? Size.inset : 0 }
    var appearance: NSAppearance? { NSAppearance(named: isDay ? .aqua : .darkAqua) }

    /// Sidebar and inspector. Clear over water: the pane draws its own glass.
    var paneFill: NSColor { showsWater ? .clear : self == .night ? Ink.night : Ink.deep }
    /// The canvas the tiles float on.
    var canvasFill: NSColor { showsWater ? .clear : self == .night ? Ink.night : Ink.floor }
    /// Tile headers and the backing under a terminal. Clear at night: the canvas shows through,
    /// so headers match the sidebar, and each terminal paints its own see-through background.
    func tileFill(terminal: NSColor) -> NSColor { self == .night ? .clear : terminal }
    /// Nearly clear rather than clear at night, so the window server still applies a blur.
    var windowFill: NSColor { self == .night ? .white.withAlphaComponent(0.001) : Ink.floor }

    static func load(from defaults: UserDefaults) -> WindowTheme {
        defaults.string(forKey: defaultsKey).flatMap(WindowTheme.init(rawValue:)) ?? .glow
    }

    func save(to defaults: UserDefaults) { defaults.set(rawValue, forKey: Self.defaultsKey) }
}

/// The terminal's own colors, from the user's Ghostty theme, for surfaces that show terminal
/// content (diffs, previews) so they read as part of the terminal; and the window's theme.
@MainActor
enum Theme {
    static private(set) var terminalBackground = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1)
    static private(set) var terminalForeground = NSColor(white: 0.9, alpha: 1)
    /// View › Theme. Changing it posts `.windowThemeChanged`; windows restyle in place.
    static private(set) var window = AppSettings.windowTheme

    static var isTranslucent: Bool { window.isTranslucent }

    static func setWindow(_ theme: WindowTheme) {
        guard theme != window else { return }
        window = theme
        AppSettings.windowTheme = theme
        applyAppearance()
        NotificationCenter.default.post(name: .windowThemeChanged, object: nil)
    }

    /// Every window, sheet, popover, menu and alert inherits it; none sets its own. Tiles stay dark
    /// by day (`TileView`), because the agents' own colours are made for a dark terminal.
    static func applyAppearance() { NSApp.appearance = window.appearance }

    static func load(from config: ghostty_config_t?) {
        guard let config else { return }
        if let bg = color(config, "background") { terminalBackground = bg }
        if let fg = color(config, "foreground") { terminalForeground = fg }
    }

    private static func color(_ config: ghostty_config_t, _ key: String) -> NSColor? {
        var value = ghostty_config_color_s()
        guard ghostty_config_get(config, &value, key, UInt(key.utf8.count)) else { return nil }
        return NSColor(srgbRed: CGFloat(value.r) / 255, green: CGFloat(value.g) / 255, blue: CGFloat(value.b) / 255, alpha: 1)
    }
}

// MARK: - Motion

enum Motion {
    static let standard: TimeInterval = 0.2
    static let quick: TimeInterval = 0.12

    @MainActor static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    @MainActor static func duration(_ base: TimeInterval) -> TimeInterval { reduced ? 0 : base }

    static let curve = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)

    /// SwiftUI: pass the view's `accessibilityReduceMotion`.
    static func animation(_ reduceMotion: Bool, _ base: TimeInterval = standard) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.2, 0, 0, 1, duration: base)
    }
}

// MARK: - Materials

extension EnvironmentValues {
    /// Draw floating surfaces solid instead of as Liquid Glass. Set by snapshot captures: glass is
    /// composited by the window server, so `cacheDisplay` renders it as a blank white sheet.
    var solidSurfaces: Bool {
        get { self[SolidSurfacesKey.self] }
        set { self[SolidSurfacesKey.self] = newValue }
    }
}

private struct SolidSurfacesKey: EnvironmentKey {
    static let defaultValue = false
}

extension View {
    /// Floating surfaces (the command palette, find bar, recap) are Liquid Glass on macOS 26
    /// when built with its SDK, and solid graphite otherwise, with Reduce Transparency, and in
    /// snapshot captures.
    func floatingSurface(cornerRadius: CGFloat = Radius.pane, fallback: Color = Tone.deep) -> some View {
        modifier(FloatingSurface(cornerRadius: cornerRadius, fallback: fallback))
    }
}

private struct FloatingSurface: ViewModifier {
    let cornerRadius: CGFloat
    let fallback: Color
    @Environment(\.solidSurfaces) private var solid
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !solid, !reduceTransparency {
            // Tinted toward paper so text stays legible over any window behind it.
            content.glassEffect(.regular.tint(fallback.opacity(0.78)), in: shape)
                .overlay(GlassEdge(shape: shape))
        } else {
            content.background(fallback, in: shape).overlay(GlassEdge(shape: shape))
        }
        #else
        content.background(fallback, in: shape).overlay(GlassEdge(shape: shape))
        #endif
    }
}

// MARK: - Components

/// A choice between a few views or values, drawn in the app's own ink instead of AppKit's
/// gray segmented control. `.underline` for tabs that switch a panel's content (the inspector);
/// `.pill` for a compact value picker (Settings panes, Quick Ask's agent).
struct SegmentedTabs<Value: Hashable>: View {
    enum Style { case underline, pill }

    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var style: Style = .pill
    @Namespace private var marker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: style == .pill ? 0 : Space.l) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                segment(option.value, option.title)
            }
        }
        .padding(style == .pill ? Space.xxs : 0)
        .background {
            if style == .pill {
                Capsule().fill(Tone.well).overlay(CapsuleEdge().ink(Tone.hairline))
            }
        }
        .animation(Motion.animation(reduceMotion), value: selection)
        .accessibilityElement(children: .contain)
    }

    private func segment(_ value: Value, _ title: String) -> some View {
        let selected = value == selection
        return Button { selection = value } label: {
            Text(title)
                .font(Typeface.callout.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? Tone.text : Tone.muted)
                .lineLimit(1)
                .padding(.horizontal, style == .pill ? Space.m : 0)
                .frame(minHeight: style == .pill ? 28 : 32)
                .frame(maxWidth: style == .pill ? .infinity : nil)
                .background {
                    if selected, style == .pill {
                        Capsule().fill(Tone.raised)
                            .matchedGeometryEffect(id: "marker", in: marker)
                    }
                }
                .overlay(alignment: .bottom) {
                    if selected, style == .underline {
                        // Bone, like every other selection: the accent is only the primary action.
                        Capsule().fill(Tone.text).frame(height: 2)
                            .matchedGeometryEffect(id: "marker", in: marker)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// A thin meter: tasks done, context used. Turns gold past `warning`.
struct Meter: View {
    let fraction: Double
    var warning: Double = 2

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(Tone.raised)
                .overlay(alignment: .leading) {
                    Capsule().fill(fraction >= warning ? Palette.attention : Tone.muted)
                        .frame(width: geometry.size.width * min(max(fraction, 0), 1))
                }
        }
        .frame(height: 4)
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }
}

/// A full-width action in a panel: icon, label, and a hover fill. Quieter than a button row
/// for lists of secondary actions.
struct ActionRow: View {
    let symbol: String
    let title: String
    var detail: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                Image(systemName: symbol)
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.muted)
                    .frame(width: 18)
                Text(title).font(Typeface.callout).foregroundStyle(Tone.text)
                Spacer(minLength: Space.xs)
                if let detail { Text(detail).font(Typeface.caption).foregroundStyle(Tone.faint) }
            }
            .padding(.horizontal, Space.s)
            .frame(minHeight: 28)
            .background(hovering ? Tone.raised : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A key cap: "⌘N".
struct KeyboardHint: View {
    let keys: String

    var body: some View {
        Text(keys)
            .font(Typeface.micro.monospaced())
            .foregroundStyle(Tone.muted)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.xxs)
            .background(Tone.raised, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .fixedSize()
            .accessibilityLabel(keys)
    }
}

/// A plain section heading, in sentence case, the way Apple's sidebars and inspectors title
/// their groups.
struct SectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: Space.s) {
            Text(title).font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted).lineLimit(1)
            Spacer(minLength: Space.xs)
            trailing().font(Typeface.caption).foregroundStyle(Tone.faint)
        }
        .accessibilityAddTraits(.isHeader)
    }
}

/// Buttons. Three roles, one shape (a capsule, `Size.button`, callout medium), used everywhere a
/// SwiftUI view has a text button:
/// - `.primaryAction`: amber fill, dark text. The one action the view exists for (Create, Send,
///   Confirm, Allow, Approve Plan, Done). At most one per view, and it takes `.defaultAction`.
/// - `.secondaryAction`: a soft wash, so it reads as a button on any panel or
///   card (Cancel, Edit, Deny, Restart, Archive). Everything that isn't the primary.
/// - `.destructiveAction`: the secondary shape with a red label, for what can't be taken
///   back in one click (Stop, Archive anyway). Never filled, so it never outshouts the primary.
/// Icon-only actions use `IconButton`; lists of actions use `ActionRow`.
struct PanelButtonStyle: ButtonStyle {
    enum Role { case primary, secondary, destructive }
    var role: Role = .secondary

    func makeBody(configuration: Configuration) -> some View {
        PanelButtonBody(label: configuration.label, pressed: configuration.isPressed, role: role)
    }
}

extension ButtonStyle where Self == PanelButtonStyle {
    static var primaryAction: PanelButtonStyle { PanelButtonStyle(role: .primary) }
    static var secondaryAction: PanelButtonStyle { PanelButtonStyle(role: .secondary) }
    static var destructiveAction: PanelButtonStyle { PanelButtonStyle(role: .destructive) }
}

/// A capsule's hairline, as a filled ring. Stroked, a shape as round as a capsule leaves a thin upright line at
/// each end. With a radius it is that of a field, which is a capsule only while it is one line high.
struct CapsuleEdge: Shape {
    var radius = CGFloat.infinity
    var width = Size.hairline

    func path(in rect: CGRect) -> Path {
        var path = Self.rounded(rect, radius)
        path.addPath(Self.rounded(rect.insetBy(dx: width, dy: width), radius - width))
        return path
    }

    private static func rounded(_ rect: CGRect, _ radius: CGFloat) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        return Path(roundedRect: rect, cornerRadius: max(0, min(radius, rect.width / 2, rect.height / 2)), style: radius.isInfinite ? .circular : .continuous)
    }

    func ink(_ color: Color) -> some View { fill(color, style: FillStyle(eoFill: true)).allowsHitTesting(false) }
}

private struct PanelButtonBody<Label: View>: View {
    let label: Label
    let pressed: Bool
    let role: PanelButtonStyle.Role
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    private var shape: Capsule { Capsule() }

    var body: some View {
        label
            .font(Typeface.callout.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, Space.m)
            .frame(minHeight: Size.button)
            .background(fill, in: shape)
            .overlay(CapsuleEdge().ink(role == .primary && isEnabled ? .white.opacity(0.28) : .clear))
            .contentShape(shape)
            // A primary that can't be pressed yet drops its amber instead: dimmed, its dark label can't be read.
            .opacity(isEnabled || role == .primary ? 1 : 0.4)
            .onHover { hovering = $0 }
    }

    private var foreground: Color {
        switch role {
        case .primary: return isEnabled ? Tone.onAccent : Tone.muted
        case .secondary: return Tone.text
        case .destructive: return Palette.failed
        }
    }

    private var fill: Color {
        if role == .primary, !isEnabled { return Tone.raised }
        if role == .primary { return Palette.accent.opacity(pressed ? 0.75 : hovering ? 0.9 : 1) }
        return pressed ? Tone.surface : hovering ? Tone.raised : Tone.raised.opacity(0.75)
    }
}

/// An on/off switch drawn in the app's ink, so its state reads the same in a key window, a
/// background one and a capture (AppKit's switch goes gray when its window isn't key). On is
/// green, the color of things that are live. Give the Toggle its real title and hide it with
/// `.labelsHidden()` where the row already shows it: VoiceOver still reads the title.
struct InkSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        InkSwitch(configuration: configuration)
    }
}

private struct InkSwitch: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let width: CGFloat = 32
    private static let height: CGFloat = 18

    var body: some View {
        let on = configuration.isOn
        Capsule()
            .fill(on ? Palette.running : Tone.raised)
            .overlay(CapsuleEdge().ink(on ? .clear : Tone.hairline))
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(.white)
                    .padding(Space.xxs)
                    .shadow(color: Tone.shadow.opacity(0.3), radius: 1, y: 0.5)
            }
            .frame(width: Self.width, height: Self.height)
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Capsule())
            .onTapGesture {
                withAnimation(Motion.animation(reduceMotion, Motion.quick)) { configuration.isOn.toggle() }
            }
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }
            }
    }
}

extension ToggleStyle where Self == InkSwitchStyle {
    static var inkSwitch: InkSwitchStyle { InkSwitchStyle() }
}

/// A checkbox in the app's ink, for a choice that belongs to a form. A button, so the keyboard reaches it.
struct InkCheckStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        InkCheck(configuration: configuration)
    }
}

private struct InkCheck: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: Space.s) {
                box(configuration.isOn)
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }

    private func box(_ on: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        return shape.fill(on ? Tone.text : Tone.well)
            .overlay(shape.strokeBorder(on ? .clear : Tone.hairline))
            .overlay {
                Image(systemName: "checkmark").font(Typeface.micro.weight(.bold)).foregroundStyle(Tone.deep)
                    .opacity(on ? 1 : 0).accessibilityHidden(true)
            }
            .frame(width: Size.mark, height: Size.mark)
    }
}

extension ToggleStyle where Self == InkCheckStyle {
    static var inkCheck: InkCheckStyle { InkCheckStyle() }
}

// MARK: - Presentation

/// Which presentation for which job:
/// - Sheet (`window.beginSheet`, SwiftUI `.sheet`): a task with several fields or a list that
///   belongs to one window (New Session, Commit, Clean Up Worktrees).
/// - Popover (`.popover`): a glance or a quick choice anchored to the control that opened it
///   (Machine, Phone Mode, Standup, Link, the plan board). Dismisses on a click outside.
/// - Alert as a sheet (`presentAlert(_:in:)`): a yes/no question or a one-line notice about
///   something in a window. App-modal `runModal` only when there is no window to attach to.
/// - Inline bar (`CloseBar`, the approval strip): a question about one tile or row, shown on it.
@MainActor
func presentAlert(_ alert: NSAlert, in window: NSWindow?, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void = { _ in }) {
    if let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible {
        alert.beginSheetModal(for: window, completionHandler: completion)
    } else {
        completion(alert.runModal())
    }
}

/// An icon-only button that shows its fill only on hover, like a toolbar button.
struct IconButton: View {
    let symbol: String
    let help: String
    var tint: Color = Tone.muted
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Typeface.caption.weight(.semibold))
                .foregroundStyle(hovering ? Tone.text : tint)
                .frame(width: Size.iconButton, height: Size.iconButton)
                .background(hovering ? Tone.raised : .clear, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A session's state as a dot: filled while something is happening, ringed while it needs you.
struct StatusDot: View {
    let state: AgentState
    var size: CGFloat = Size.statusDot

    var body: some View {
        Circle()
            .fill(Palette.status(state))
            .frame(width: size, height: size)
            .overlay {
                if state.needsAttention {
                    Circle().strokeBorder(Palette.attention.opacity(0.35), lineWidth: 2)
                        .frame(width: size + Space.xs + 1, height: size + Space.xs + 1)
                }
            }
            .frame(width: size + Space.xs + 1, height: size + Space.xs + 1)
            .accessibilityLabel(state.phrase)
    }
}

/// A session's state as a symbol whose shape carries the meaning as well as its color, so the
/// states stay apart for color-blind users and in grayscale: a dotted ring starting, a half-filled
/// ring working, a filled "!" needing you, a check done, an open ring idle, an octagon failed, a
/// stop ring exited, a moon asleep. One weight and one size per slot, centered in a fixed square
/// so rows line up whatever the glyph.
struct StateGlyph: View {
    let state: AgentState
    var done = false
    var asleep = false
    /// The slot's side; the glyph is drawn a little smaller inside it.
    var slot: CGFloat = Size.stateGlyph

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: slot - 3, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: slot, height: slot)
            .accessibilityLabel(asleep ? "Asleep" : done ? "Done" : state.phrase)
    }

    var symbol: String {
        if asleep { return "moon.zzz.fill" }
        if done { return "checkmark.circle.fill" }
        return state.glyph
    }

    private var color: Color {
        if asleep { return Tone.faint }
        if done { return Palette.running }
        return state == .idle ? Tone.faint : Palette.status(state)
    }
}

extension AgentState {
    /// The SF Symbol for a state. No two states share a shape.
    var glyph: String {
        switch self {
        case .starting: return "circle.dotted"
        case .working: return "circle.lefthalf.filled"
        case .needsInput: return "exclamationmark.circle.fill"
        case .idle: return "circle"
        case .failed: return "xmark.octagon.fill"
        case .exited: return "stop.circle"
        case .running: return "circle.fill"
        }
    }
}

/// A sleeping agent: quiet, not a status that asks for anything.
struct AsleepMark: View {
    var body: some View {
        Image(systemName: "moon.zzz")
            .font(Typeface.caption)
            .foregroundStyle(Tone.faint)
            .accessibilityLabel("Asleep")
    }
}

/// A small rounded tag: "+128 −41", ":5173", "3 queued".
struct Tag: View {
    let text: String
    var tint: Color = Tone.muted
    var mono = false

    var body: some View {
        Text(text)
            .font(mono ? Typeface.micro.monospaced() : Typeface.micro)
            .foregroundStyle(tint)
            .padding(.horizontal, Space.xs + 1)
            .padding(.vertical, 1)
            .background(tint.opacity(0.12), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

/// "+128 −41" in the diff colors.
struct DiffCount: View {
    let added: Int
    let removed: Int

    var body: some View {
        HStack(spacing: Space.xs) {
            Text("+\(added)").foregroundStyle(Palette.running)
            Text("−\(removed)").foregroundStyle(Palette.failed)
        }
        .font(Typeface.micro.monospacedDigit())
        .accessibilityLabel("\(added) added, \(removed) removed")
    }
}

/// A centered message for an empty panel.
struct EmptyMessage: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: Space.s) {
            Image(systemName: symbol)
                .font(Typeface.title.weight(.light))
                .foregroundStyle(Tone.faint)
                .padding(.bottom, Space.xs)
            Text(title).font(Typeface.headline).foregroundStyle(Tone.text)
            Text(detail)
                .font(Typeface.callout)
                .foregroundStyle(Tone.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Space.xl)
        .padding(.top, Space.xxl + Space.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// A thin rule between regions.
struct Hairline: View {
    var body: some View { Rectangle().fill(Tone.hairline).frame(height: Size.hairline) }
}

/// Sandtrout's mark: the app icon itself, so the two always match. In a line of text or a list, where
/// the icon's own margin would leave little of it, only the ring.
struct WaveMark: View {
    var isSmall = false

    var body: some View {
        // Read from the bundle: NSApp.applicationIconImage can be a stale copy cached by macOS.
        Image(nsImage: (isSmall ? BrandMark.image(side: Size.avatar) : nil)
              ?? Bundle.main.image(forResource: "AppIcon") ?? NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .accessibilityHidden(true)
    }
}

/// One glyph language everywhere: agents are their own logos (Claude, OpenAI), everything else a
/// plain symbol.
struct KindMark: View {
    let kind: SessionKind
    var font: Font = Typeface.caption
    /// The logo's side; the same everywhere so marks line up across cards, tiles and lists.
    var size: CGFloat = Size.mark

    var body: some View {
        if let image = AgentMarkImage.image(for: kind) {
            Image(nsImage: image).renderingMode(.template).resizable().interpolation(.high).scaledToFit().frame(width: size, height: size)
        } else if let letter = kind.monogram {
            Text(letter).font(font.weight(.bold)).fontDesign(.rounded)
        } else {
            // One weight for every kind symbol, so a shell, a server and a browser read as a set.
            Image(systemName: kind.symbol).font(font.weight(.medium)).imageScale(.medium)
        }
    }
}

/// The agent's own logo, as a single-color template image bundled under Resources/Mark. Without
/// the file the monogram letter is drawn instead.
enum AgentMarkImage {
    private static var cache: [SessionKind: NSImage?] = [:]

    static func image(for kind: SessionKind) -> NSImage? {
        if let cached = cache[kind] { return cached }
        let name: String? = { switch kind { case .claude: return "claude"; case .codex: return "openai"; default: return nil } }()
        let image = name.flatMap { Bundle.main.url(forResource: $0, withExtension: "png", subdirectory: "Mark") }
            .flatMap { NSImage(contentsOf: $0) }
        image?.isTemplate = true
        cache[kind] = image
        return image
    }
}

/// The agent's logo, bare, in its own color; other kinds keep the quiet square. State is shown by
/// the words and pill beside it, so the mark never changes color and nothing else competes.
struct AgentAvatar: View {
    let kind: SessionKind
    var dimmed = false

    var body: some View {
        let isAgent = AgentMarkImage.image(for: kind) != nil
        KindMark(kind: kind, font: Typeface.body)
            .foregroundStyle(kind.tint.opacity(dimmed ? 0.45 : 1))
            // The avatar's column stays the same width, so rows below line up with the name.
            .frame(width: Size.avatar, height: Size.avatar)
            .background(isAgent ? Color.clear : Tone.surface, in: RoundedRectangle(cornerRadius: Radius.control + 1, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Icon tight against its title, as in Finder's status bars.
struct CompactLabelStyle: LabelStyle {
    /// Only the icon, where space is short (a narrow tile's header); the caller gives it a tooltip.
    var iconOnly = false

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Space.xs - 1) {
            configuration.icon.imageScale(.small)
            if !iconOnly { configuration.title }
        }
    }
}

// MARK: - Vocabulary

extension SessionKind {
    var symbol: String {
        switch self {
        case .claude: return "c.square"
        case .codex: return "x.square"
        case .agy: return "a.square"
        case .shell: return "terminal"
        // A rack reads as "a server"; the old bolt read as "power" or "fast".
        case .server: return "server.rack"
        case .browser: return "globe"
        }
    }

    /// Agents are drawn as a letter rather than a symbol.
    var monogram: String? {
        switch self {
        case .claude: return "C"
        case .codex: return "X"
        case .agy: return "A"
        default: return nil
        }
    }

    var tint: Color {
        switch self {
        case .claude: return Palette.claude
        case .codex: return Palette.codex
        case .agy: return Palette.agy
        case .shell, .server, .browser: return Tone.muted
        }
    }
}

extension AgentState {
    /// The one status vocabulary used everywhere: Working, Needs you, Done, Idle (+ Failed,
    /// Exited, Running for processes).
    var phrase: String {
        switch self {
        case .starting: return "Starting"
        case .working: return "Working"
        case .needsInput: return "Needs you"
        case .idle: return "Idle"
        case .failed: return "Failed"
        case .exited(let code): return code == 0 ? "Exited" : "Exit \(code)"
        case .running: return "Running"
        }
    }
}

extension TerminalSession {
    /// A standing handoff can outlive the actual wait. Once Naib leaves the decision
    /// to the owner, toldAt is cleared even if later questions are still delegated.
    var waitingOnNaib: Bool {
        guard case .needsInput(let reason) = state, !Self.isUsersOwn(reason) else { return false }
        return delegation?.toldAt != nil
    }

    /// Its turn is over, and commands or helpers of its own still run.
    var waitsForItsOwn: Bool { state == .working && brainFacts?.waitsFor.isEmpty == false }

    /// Idle after finishing a turn reads as "Done"; idle before any work reads as "Idle".
    var statusWord: String {
        if isAsleep { return "Asleep" }
        if isWaking { return "Waking…" }
        if silence != nil { return "Unknown" }
        if waitingOnNaib { return "With Naib" }
        if let pending = pendingWork() { return pending.label }
        if waitsForItsOwn { return "Waiting" }
        if state == .idle, summary != nil || !timeline.isEmpty { return "Done" }
        return state.phrase
    }
}

extension NSColor {
    var luminance: CGFloat {
        guard let rgb = usingColorSpace(.sRGB) else { return 0 }
        return 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
    }
}

func elapsed(since date: Date, now: Date = Date()) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    if seconds < 60 { return "\(seconds)s" }
    if seconds < 3600 { return "\(seconds / 60)m" }
    if seconds < 86_400 { return "\(seconds / 3600)h" }
    return "\(seconds / 86_400)d"
}

/// When a label showing `elapsed(since:)` is drawn again: every `step` seconds in the first minute,
/// then as each minute ends. Hours and days change less often, but a tick set hours ahead could
/// come late after the Mac slept. Without `since` the label doesn't show the time, and never ticks.
struct ElapsedSchedule: TimelineSchedule {
    let since: Date?
    var step: TimeInterval = 1

    /// Past the change, so rounding can't leave the old text up until the tick after.
    private static let margin: TimeInterval = 0.02

    func entries(from start: Date, mode: TimelineScheduleMode) -> UnfoldFirstSequence<Date> {
        sequence(first: start) { next(after: $0) }
    }

    private func next(after date: Date) -> Date? {
        guard let since else { return nil }
        let age = max(0, date.timeIntervalSince(since))
        let unit = age < 60 ? step : 60
        return since.addingTimeInterval(((age / unit).rounded(.down) + 1) * unit + Self.margin)
    }
}

extension Notification.Name {
    static let windowThemeChanged = Notification.Name("KuronamiWindowThemeChanged")
}

/// The canvas terminals float on: flat graphite.
final class InkCanvas: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    @MainActor func applyTheme() { layer?.backgroundColor = Theme.window.canvasFill.cg(in: self) }
}

/// Empty chrome the window is dragged by: the sidebar's top inset, the canvas's top edge.
/// Double-click zooms or minimizes, as the system setting says.
final class WindowDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window, window.isMovable else { return }
        guard event.clickCount == 2 else { window.performDrag(with: event); return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }
}

/// `WindowDragView` behind SwiftUI content.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragView { WindowDragView() }
    func updateNSView(_ view: WindowDragView, context: Context) {}
}

// MARK: - Naib

extension Size {
    /// Naib CLI's badge in the corner of the Sandtrout mark.
    static let markBadge: CGFloat = 14
}
