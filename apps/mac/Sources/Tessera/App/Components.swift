import AppKit
import SwiftUI
import TesseraCore

// Shared SwiftUI components of the design system (apps/mac/DESIGN.md §4). Views compose these
// rather than styling controls ad hoc; every value comes from `Theme`.

// MARK: - Buttons

/// Rectangular buttons with one radius (6) and three heights (20 / 24 / 28): never capsules.
struct ThemeButtonStyle: ButtonStyle {
    enum Kind { case bordered, borderless, primary, destructive }
    var kind: Kind = .bordered
    var height: CGFloat = Theme.Height.regular
    /// Icon-only buttons are square.
    var square = false

    func makeBody(configuration: Configuration) -> some View {
        ThemeButtonBody(configuration: configuration, kind: kind, height: height, square: square)
    }
}

private struct ThemeButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let kind: ThemeButtonStyle.Kind
    let height: CGFloat
    let square: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var body: some View {
        let pressed = configuration.isPressed
        configuration.label
            .font(height <= Theme.Height.small ? Theme.Fonts.caption : Theme.Fonts.label)
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, square ? 0 : (height <= Theme.Height.small ? Theme.Space.s : Theme.Space.m - Theme.Space.xxs))
            .frame(minWidth: square ? height : nil, minHeight: height, maxHeight: height)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.control).fill(fill(pressed: pressed)))
            .overlay {
                if kind == .bordered {
                    RoundedRectangle(cornerRadius: Theme.Radius.control)
                        .strokeBorder(Theme.hairlineStrong, lineWidth: Theme.Space.hairline)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
            // UX-17: a disabled primary button is a quiet bordered one, not a dim amber blob whose
            // dark title cannot be read ("Keep the pick, reject the rest", "Export 0").
            .opacity(enabled || kind == .primary ? 1 : Theme.Opacity.disabled)
            .onHover { hovering = $0 && enabled }
    }

    private var foreground: Color {
        switch kind {
        case .primary: enabled ? Theme.textOnAccent : Theme.textSecondary
        case .destructive: Theme.reject
        case .bordered, .borderless: Theme.textPrimary
        }
    }

    private func fill(pressed: Bool) -> Color {
        switch kind {
        case .primary: return !enabled ? Theme.raised : pressed ? Theme.accent.opacity(0.8) : hovering ? Theme.accent.opacity(0.9) : Theme.accent
        case .bordered: return pressed ? Theme.pressed : hovering ? Theme.hover : Theme.raised
        case .borderless, .destructive: return pressed ? Theme.pressed : hovering ? Theme.hover : Theme.clear
        }
    }
}

extension ButtonStyle where Self == ThemeButtonStyle {
    static var themeBordered: ThemeButtonStyle { ThemeButtonStyle(kind: .bordered) }
    static var themeBorderless: ThemeButtonStyle { ThemeButtonStyle(kind: .borderless) }
    static var themePrimary: ThemeButtonStyle { ThemeButtonStyle(kind: .primary) }
    static func theme(_ kind: ThemeButtonStyle.Kind, height: CGFloat = Theme.Height.regular, square: Bool = false) -> ThemeButtonStyle {
        ThemeButtonStyle(kind: kind, height: height, square: square)
    }
}

/// Sheet footer buttons: 28 pt, the default action filled with the accent (primary action right).
extension View {
    func sheetButton(primary: Bool = false) -> some View {
        buttonStyle(ThemeButtonStyle(kind: primary ? .primary : .bordered, height: Theme.Height.large))
    }
}

// MARK: - Width contracts (WP M2-56)

/// A view that takes its ideal width when there is room and gives width back (to a truncating
/// label inside) when there is not. `fixedSize()` would keep the ideal width even when that is
/// wider than the proposal, painting past the parent (audit D05); `.frame(maxWidth: .infinity)`
/// alone lets pop-up menus stretch to the full row.
struct HugCompressible: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(.unspecified)
        let width = min(ideal.width, proposal.width ?? ideal.width)
        let fitted = content.sizeThatFits(ProposedViewSize(width: width, height: proposal.height ?? ideal.height))
        return CGSize(width: width, height: min(fitted.height, proposal.height ?? fitted.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

extension View {
    /// Ideal width when it fits, less when it does not (see `HugCompressible`).
    func hugCompressible() -> some View {
        HugCompressible { self }
    }
}

// MARK: - Menus

/// A pull-down that looks like a bordered button with a chevron.
struct ThemeMenuStyle: MenuStyle {
    var height: CGFloat = Theme.Height.regular
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        // `.button` + `.plain` keeps the label in the text colour (a borderless menu takes the tint).
        // M2-56 (audit D05): the title hugs its ideal width when there is room and truncates when
        // there is not; the chevron never compresses. A two-axis `fixedSize()` here used to keep
        // the full title even when the row was narrower, painting past the inspector's edge.
        HStack(spacing: Theme.Space.xs) {
            Menu(configuration)
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .hugCompressible()
            Image(systemName: "chevron.down")
                .font(Theme.Fonts.iconSmall)
                .imageScale(.small)
                .foregroundStyle(Theme.textTertiary)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .fixedSize()
        }
        .font(height <= Theme.Height.small ? Theme.Fonts.caption : Theme.Fonts.label)
        .foregroundStyle(Theme.textPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, Theme.Space.s)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.control).fill(active ? Theme.accentSubtle : Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
            .strokeBorder(active ? Theme.accent.opacity(0.5) : Theme.hairlineStrong, lineWidth: Theme.Space.hairline))
    }
}

/// A pop-up choice in the `ThemeMenuStyle` family (inspector rows); the current value is the
/// label and the menu shows a checkmark on it.
struct MenuPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    var height: CGFloat = Theme.Height.small

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                ForEach(options.indices, id: \.self) { i in Text(options[i].title).tag(options[i].value) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            // Long names (ICC profiles) truncate in the middle at the width the row actually
            // gives (measured by layout, not a character count); the menu lists them in full.
            Text(options.first { $0.value == selection }?.title ?? "")
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .menuStyle(ThemeMenuStyle(height: height))
    }
}

/// An icon-only pull-down (overflow menus, add menus).
struct IconMenuStyle: MenuStyle {
    func makeBody(configuration: Configuration) -> some View {
        Menu(configuration)
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize()
            .frame(width: Theme.Height.regular, height: Theme.Height.regular)
    }
}

// MARK: - Segmented control

/// Segmented control: a well-coloured track with the chosen segment raised. Neutral, not accent:
/// the accent marks content selection and focus, not a control's mode.
struct SegmentedPicker<Value: Hashable>: View {
    struct Segment {
        let value: Value
        let title: String
        var symbol: String? = nil
        var help: String? = nil
    }

    @Binding var selection: Value
    let segments: [Segment]
    var height: CGFloat = Theme.Height.regular
    /// Stretch segments to fill the width (inspector) or hug the titles (toolbars, sheets).
    var fill = true
    /// UX-16: the mode control of the toolbar: 13 pt titles, the chosen segment filled with ink
    /// (`textPrimary`) and its title in the canvas colour, semibold, on the panel ground.
    var prominent = false
    var accessibilityPrefix: String? = nil
    @Environment(\.isEnabled) private var enabled

    /// The track's inset; a segment fills the row inside it, so its hit target is the whole row
    /// (UX-15 item 25).
    private var inset: CGFloat { prominent ? Theme.Space.xs - Theme.Space.hairline : Theme.Space.xxs }

    var body: some View {
        HStack(spacing: Theme.Space.xxs) {
            ForEach(segments.indices, id: \.self) { i in
                let s = segments[i]
                SegmentButton(segment: s, on: s.value == selection, height: height - 2 * inset, fill: fill, prominent: prominent) {
                    selection = s.value
                }
                .accessibilityIdentifierIfPresent(accessibilityPrefix.map { "\($0).\(i)" })
            }
        }
        .padding(inset)
        .fixedSize(horizontal: !fill, vertical: false)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: prominent ? Theme.Radius.card : Theme.Radius.control).fill(prominent ? Theme.panel : Theme.well))
        .overlay(RoundedRectangle(cornerRadius: prominent ? Theme.Radius.card : Theme.Radius.control)
            .strokeBorder(prominent ? Theme.clear : Theme.hairline, lineWidth: Theme.Space.hairline))
        .opacity(enabled ? 1 : Theme.Opacity.disabled)
        .accessibilityElement(children: .contain)
    }

    /// One segment: the full row height is its hit target and its fill; hovering an unchosen
    /// segment shows the hover fill (UX-15 item 25: the mode control took AX presses but not
    /// every click, and gave no hover).
    private struct SegmentButton: View {
        let segment: Segment
        let on: Bool
        let height: CGFloat
        let fill: Bool
        let prominent: Bool
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                HStack(spacing: Theme.Space.xs) {
                    if let symbol = segment.symbol { Image(systemName: symbol).font(Theme.Fonts.iconSmall) }
                    if !segment.title.isEmpty { Text(segment.title) }
                }
                .font(prominent ? Theme.Fonts.body : height <= Theme.Height.small ? Theme.Fonts.caption : Theme.Fonts.label)
                .fontWeight(on ? (prominent ? .semibold : .medium) : .regular)
                .lineLimit(1)
                .foregroundStyle(on ? (prominent ? Theme.canvas : Theme.textPrimary)
                                 : hovering ? Theme.textPrimary : prominent ? Theme.textTertiary : Theme.textSecondary)
                .padding(.horizontal, prominent ? Theme.Space.l : Theme.Space.s)
                // UX-16 (item 35): a hugging segment keeps its title's width whatever the toolbar
                // proposes ("Deliv…" at 2000 pt); the padded row is still the hit target.
                .fixedSize(horizontal: !fill, vertical: false)
                .frame(maxWidth: fill ? .infinity : nil)
                .frame(height: height)
                .background(RoundedRectangle(cornerRadius: prominent ? Theme.Radius.control : Theme.Radius.chip)
                    .fill(on ? (prominent ? Theme.textPrimary : Theme.raised) : hovering ? Theme.hover : Theme.clear)
                    .shadow(color: on && !prominent ? Theme.shadow.opacity(0.4) : Theme.clear, radius: 1, y: 0.5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(segment.help ?? segment.title)
            .accessibilityLabel(segment.title.isEmpty ? (segment.help ?? "") : segment.title)
            .accessibilityAddTraits(on ? .isSelected : [])
        }
    }
}

// MARK: - Icon button

/// Square icon button for tool toggles (targeted adjustment, straighten, mask tools).
struct IconButton: View {
    let symbol: String
    let help: String
    var on = false
    var size: CGFloat = Theme.Height.regular
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(size <= Theme.Height.small ? Theme.Fonts.iconSmall : Theme.Fonts.icon)
                .foregroundStyle(on ? Theme.accent : Theme.textSecondary)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.control)
                    .fill(on ? Theme.accentSubtle : hovering ? Theme.hover : Theme.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : Theme.Opacity.disabled)
        .onHover { hovering = $0 && enabled }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - Chips

/// One chip family: 16 pt (on images) or 20 pt (panels) tall, radius 4, 11 pt medium, sentence case.
struct Chip: View {
    enum Style { case filled, outlined, neutral }
    let text: String
    var color: Color = Theme.textSecondary
    var style: Style = .neutral
    var height: CGFloat = Theme.Height.small

    var body: some View {
        Text(text)
            .font(Theme.Fonts.captionMedium)
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(style == .filled ? Theme.textOnAccent : style == .outlined ? color : Theme.textSecondary)
            .padding(.horizontal, Theme.Space.s - Theme.Space.xxs)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.chip)
                .fill(style == .filled ? color : style == .neutral ? Theme.raised : Theme.clear))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.chip)
                .strokeBorder(style == .outlined ? color.opacity(0.6) : style == .neutral ? Theme.hairline : Theme.clear,
                              lineWidth: Theme.Space.hairline))
    }
}

// MARK: - Panels

/// Collapsible inspector section: 32 pt header, title in 12 pt semibold, a chevron that turns.
/// Open/closed state persists per panel.
struct PanelSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @AppStorage private var expanded: Bool
    @State private var hovering = false
    private let headerIdentifier: String?

    init(_ title: String, expanded: Bool = true, headerIdentifier: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.headerIdentifier = headerIdentifier
        self.content = content()
        _expanded = AppStorage(wrappedValue: expanded, "InspectorPanel." + title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: Theme.Space.s) {
                    Text(title)
                        .font(Theme.Fonts.labelSemibold)
                        .foregroundStyle(expanded ? Theme.textPrimary : Theme.textSecondary)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(Theme.Fonts.iconSmall)
                        .foregroundStyle(hovering ? Theme.textSecondary : Theme.textTertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, Theme.Space.gutter)
                .frame(height: Theme.Height.sectionHeader)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityLabel(title)
            .accessibilityIdentifierIfPresent(headerIdentifier)
            .accessibilityValue(expanded ? "expanded" : "collapsed")
            if expanded {
                content
                    .padding(.horizontal, Theme.Space.gutter)
                    .padding(.bottom, Theme.Space.l)
            }
            Hairline()
        }
    }
}

/// Group label inside a panel ("Tone", "Sharpening").
struct SubHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title)
            .font(Theme.Fonts.captionMedium)
            .foregroundStyle(Theme.textSecondary)
            .padding(.top, Theme.Space.m)
            .padding(.bottom, Theme.Space.xs)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A sub-panel of an Edit section (UX-18, FOLLOWUPS 50): the tone curve, the colour mixer and
/// colour grading sit in a bordered card under a caption title, as LightCraft's sub-panels do, so
/// the section's own sliders and an embedded editor read as two levels.
struct SubCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(Theme.Fonts.captionMedium)
                .foregroundStyle(Theme.textSecondary)
                .padding(.bottom, Theme.Space.xs)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .padding(Theme.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card)
            .strokeBorder(Theme.hairline, lineWidth: Theme.Space.hairline))
        .padding(.top, Theme.Space.m)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// Key / value row: a fixed label column so values align across a panel.
struct InfoRow: View {
    let label: String
    let value: String
    var labelWidth: CGFloat = Theme.Width.label
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Text(label).foregroundStyle(Theme.textSecondary).frame(width: labelWidth, alignment: .leading)
            Text(value).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .font(Theme.Fonts.caption)
        .monospacedDigit()
    }
}

/// Text-field container matching the control family (radius 6, hairline, 24 pt): wraps the
/// borderless rule field in the filter bar and the smart-album sheet.
struct FieldContainer<Content: View>: View {
    var symbol: String?
    var invalid = false
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            if let symbol { Image(systemName: symbol).font(Theme.Fonts.iconSmall).foregroundStyle(Theme.textTertiary) }
            content
        }
        .padding(.horizontal, Theme.Space.s)
        .frame(height: Theme.Height.regular)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.control).fill(Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
            .strokeBorder(invalid ? Theme.reject : Theme.hairlineStrong, lineWidth: Theme.Space.hairline))
    }
}

/// Explanatory text inside panels and sheets.
struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(Theme.Fonts.caption)
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 1 px separator.
struct Hairline: View {
    var vertical = false
    var body: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(width: vertical ? Theme.Space.hairline : nil, height: vertical ? nil : Theme.Space.hairline)
    }
}

/// Inline warning / error line with an icon (colour is never the only signal).
struct StatusLine: View {
    enum Kind { case warning, error, success }
    let text: String
    var kind: Kind = .error
    var body: some View {
        Label {
            Text(text).foregroundStyle(Theme.textPrimary)
        } icon: {
            Image(systemName: kind == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(kind == .error ? Theme.reject : kind == .warning ? Theme.warning : Theme.keep)
        }
        .font(Theme.Fonts.caption)
    }
}

// MARK: - Sheets

/// Sheet chrome: header (title, subtitle, trailing accessory), content, footer with the primary
/// action on the right. 16 pt edges, 1 px hairlines between the three parts.
struct SheetScaffold<Accessory: View, Content: View, Leading: View, Actions: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content
    @ViewBuilder var leading: Leading
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: Theme.Space.m) {
                VStack(alignment: .leading, spacing: Theme.Space.xxs) {
                    Text(title).font(Theme.Fonts.title).foregroundStyle(Theme.textPrimary)
                    if let subtitle {
                        Text(subtitle).font(Theme.Fonts.caption).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: Theme.Space.s)
                accessory
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.m)
            Hairline()
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Hairline()
            HStack(spacing: Theme.Space.s) {
                leading
                Spacer(minLength: Theme.Space.s)
                actions
            }
            .font(Theme.Fonts.caption)
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.m)
        }
        .background(Theme.panel)
        .tint(Theme.accent)
    }
}

// MARK: - HUD, progress, empty state

/// Floating bar over the photo (mask tools, brush settings): heavy material, 8 pt radius.
struct HUDBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.card)
            .fill(Theme.hud)
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).strokeBorder(Theme.hairline, lineWidth: Theme.Space.hairline))
            .shadow(color: Theme.shadow.opacity(0.55), radius: Theme.Space.s, y: Theme.Space.xxs)
    }
}

/// Non-modal job progress above the status bar (import, export, print).
struct ProgressStrip<Trailing: View>: View {
    let title: String
    let done: Int
    let total: Int
    var detail: String = ""
    var current: String = ""
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            Hairline()
            HStack(spacing: Theme.Space.m) {
                Text(title).font(Theme.Fonts.captionMedium).foregroundStyle(Theme.textPrimary)
                if total > 0 {
                    ProgressView(value: Double(min(done, total)), total: Double(max(total, 1)))
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(width: 160)
                    Text("\(done) / \(total)" + detail).font(Theme.Fonts.captionNumeric).foregroundStyle(Theme.textSecondary)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(current).font(Theme.Fonts.caption).foregroundStyle(Theme.textTertiary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: Theme.Space.s)
                trailing
            }
            .padding(.horizontal, Theme.Space.gutter)
            .frame(height: Theme.Height.progressBar)
        }
        .background(Theme.panel)
        .tint(Theme.accent)
    }
}

struct EmptyStateContent<Actions: View>: View {
    let symbol: String
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: Theme.Space.m) {
            Image(systemName: symbol).font(Theme.Fonts.iconLarge).foregroundStyle(Theme.textTertiary)
            Text(title).font(Theme.Fonts.headline).foregroundStyle(Theme.textPrimary)
            Text(message).font(Theme.Fonts.label).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
            HStack(spacing: Theme.Space.s) { actions }.padding(.top, Theme.Space.s)
        }
        .padding(Theme.Space.xxl)
    }
}

// An omitted identifier leaves shared controls outside document mode unchanged.
extension View {
    @ViewBuilder
    func accessibilityIdentifierIfPresent(_ identifier: String?) -> some View {
        if let identifier { accessibilityIdentifier(identifier) } else { self }
    }
}
