import AppKit
import TesseraCore
import SwiftUI

/// Library properties are separate from the controls that edit one photo.
struct InspectorView: View {
    let model: AppModel

    var body: some View {
        // UX-17 (item 48): with nothing focused the panel says what Edit needs instead of
        // showing empty Image and Selection sections.
        if model.focusedItem == nil, !model.isReviewing {
            VStack(spacing: Theme.Space.s) {
                Text("No photo").font(Theme.Fonts.title).foregroundStyle(Theme.textPrimary)
                Text(model.photoEditAvailabilityHint).font(Theme.Fonts.body).foregroundStyle(Theme.textTertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Theme.Space.l)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.panel)
            .accessibilityIdentifier("library.panel.empty")
        } else {
            sections
        }
    }

    private var sections: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PanelSection("Image", headerIdentifier: "library.panel.Image") { ImageInfoPanel(model: model) }
                PanelSection("Selection", headerIdentifier: "library.panel.Selection") { SelectionPanel(model: model).disabled(model.isCachedPreviewLibrary) }
                // UX-15 (item 22): one short line per section at most, the rest in tooltips;
                // Keywords and Metadata start collapsed in Cull (the person's choice is
                // remembered); Edit is a mode, so there is no "Photo Edit" section.
                if model.isEngineBacked && !model.isCachedPreviewLibrary {
                    PanelSection("Assist", headerIdentifier: "library.panel.Assist") { AssistPanel(model: model) }
                    PanelSection("People", expanded: false, headerIdentifier: "library.panel.People") { PeoplePanel(model: model) }
                    PanelSection("Agent Edit", headerIdentifier: "library.panel.AgentEdit") { AgentEditPanel(model: model) }
                    PanelSection("Keywords", expanded: false, headerIdentifier: "library.panel.Keywords") { KeywordsPanel(model: model, library: model.collections) }
                    PanelSection("Metadata", expanded: false, headerIdentifier: "library.panel.Metadata") { MetadataPanel(model: model, library: model.collections) }
                }
            }
        }
        .scrollIndicators(.never)
        .background(Theme.panel)
        .tint(Theme.accent)
    }
}

struct ImageInfoPanel: View {
    let model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if let item = model.focusedItem {
                InfoRow(label: "File", value: item.name)
                InfoRow(label: "Type", value: item.kind.rawValue)
                InfoRow(label: "Size", value: sizeText(item))
                InfoRow(label: "Captured", value: item.captureDate == .distantPast ? "—"
                    : item.captureDate.formatted(.dateTime.year().month().day().hour().minute().second()))
                InfoRow(label: "Group", value: "G\(item.groupID + 1) · frame \(model.indexInGroup(of: item) + 1) of \(model.groupSize(of: item))"
                        + (model.focusedIsBest ? " · suggested best" : ""))
                InfoRow(label: "Status", value: statusText)
            } else {
                Hint("No image selected")
            }
        }
    }
}

extension ImageInfoPanel {
    /// Known from the file, or from the develop session (active area, display orientation).
    private func sizeText(_ item: PhotoItem) -> String {
        if item.pixelWidth > 0 { return "\(item.pixelWidth) × \(item.pixelHeight)" }
        _ = model.developStatus
        guard let d = model.develop, d.itemID == item.id else { return "—" }
        let (w, h) = d.info.orientation >= 5 ? (d.info.height, d.info.width) : (d.info.width, d.info.height)
        return "\(w) × \(h)"
    }

    private var statusText: String {
        let st = model.focusedStatus
        if st.isCachedDeclaration { return "Cached declaration · Edit status not checked" }
        let phase = st.phase.rawValue.capitalized
        return st.albums.isEmpty ? phase : phase + " · in " + st.albums.joined(separator: ", ")
    }
}

struct SelectionPanel: View {
    let model: AppModel
    var body: some View {
        let s = model.focusedState
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.xs) {
                DecisionChip(title: "Reject", key: "X", on: s.decision == .reject, color: Theme.Palette.reject) { model.dispatch(.cull(.reject)) }
                DecisionChip(title: "Undecided", key: "U", on: s.decision == .undecided, color: Theme.Palette.textSecondary) { model.dispatch(.cull(.undecided)) }
                DecisionChip(title: "Keep", key: "P", on: s.decision == .keep, color: Theme.Palette.keep) { model.dispatch(.cull(.keep)) }
            }
            HStack(spacing: Theme.Space.xs) {
                ForEach(1...3, id: \.self) { g in
                    DecisionChip(title: CullState.gradeNames[g], key: "\(g)", on: s.grade == g, color: Theme.Palette.keep) {
                        model.dispatch(.cull(.grade(UInt8(g))))
                    }
                }
            }
            HStack(spacing: Theme.Space.xs) {
                ForEach(6...9, id: \.self) { m in
                    DecisionChip(title: "", key: "\(m)", on: s.mark == m, color: MarkStyle.color(UInt8(m)), swatch: true) {
                        model.dispatch(.cull(.mark(UInt8(m))))
                    }
                    .help(MarkStyle.name(UInt8(m)))
                }
                DecisionChip(title: model.basketTarget, key: "B", on: s.inBasket, color: Theme.Palette.basket) { model.dispatch(.cull(.toggleBasket)) }
                    .help("Add to / remove from the basket target album")
            }
            if s.mark != 0 {
                Hint("Mark: \(MarkStyle.name(s.mark))")
            }
            if model.selectionCount > 1 {
                Hint("Applies to \(model.selectionCount) selected images")
            }
        }
    }
}

/// A cull action with its key. On: the semantic colour as a 1 px outline, a subtle tint and
/// the title in that colour; off: a neutral bordered control. One height (24), radius 6.
struct DecisionChip: View {
    let title: String
    let key: String
    let on: Bool
    let color: NSColor
    /// Marks show their colour as a swatch even when off.
    var swatch = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let c = Color(nsColor: color)
        Button(action: action) {
            HStack(spacing: Theme.Space.xs + Theme.Space.xxs) {
                if swatch {
                    RoundedRectangle(cornerRadius: Theme.Space.xxs).fill(c).frame(width: Theme.Space.s, height: Theme.Space.s)
                }
                Text(key).font(Theme.Fonts.caption).monospacedDigit()
                    .foregroundStyle(on ? c : Theme.textTertiary)
                if !title.isEmpty {
                    Text(title).font(Theme.Fonts.caption).lineLimit(1)
                        .foregroundStyle(on ? c : Theme.textPrimary)
                }
            }
            .padding(.horizontal, Theme.Space.s)
            .frame(minWidth: Theme.Height.regular, minHeight: Theme.Height.regular, maxHeight: Theme.Height.regular)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.control)
                .fill(on ? c.opacity(0.16) : hovering ? Theme.hover : Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
                .strokeBorder(on ? c.opacity(0.7) : Theme.hairline, lineWidth: Theme.Space.hairline))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title.isEmpty ? "Key \(key)" : "\(title), key \(key)")
        .accessibilityIdentifier("library.selection.\(key)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Bridges one `ValueSlider` into SwiftUI. SwiftUI only re-runs `updateNSView` when the focused
/// image, the develop revision (open, undo, reset) or the dial's highlight changes; drag updates
/// bypass SwiftUI entirely.
struct AdjustmentSlider: NSViewRepresentable {
    let model: AppModel
    let key: BasicKey
    let itemID: Int?
    let revision: Int
    @Environment(\.highlightedDevelopControl) private var highlighted

    final class Coordinator {
        var itemID: Int?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ValueSlider {
        let s = ValueSlider(frame: .zero)
        s.title = key.title
        s.setAccessibilityIdentifier("develop.basic.\(key.rawValue)")
        s.setAccessibilityLabel(key.title)
        s.minValue = key.range.lowerBound
        s.maxValue = key.range.upperBound
        s.defaultValue = key.defaultValue
        s.valueFormat = key.format
        s.step = key.step
        s.trackColors = key.trackColors
        let coordinator = context.coordinator
        s.onChange = { [weak model] value, isFinal in
            guard let model, let id = coordinator.itemID else { return }
            if isFinal { model.dispatch(.adjustment(key, value, itemID: id)) }
            else { model.setAdjustment(key, value, final: false, for: id) }
        }
        return s
    }

    func updateNSView(_ s: ValueSlider, context: Context) {
        let enabled = itemID != nil && key.parameter != nil
        context.coordinator.itemID = enabled ? itemID : nil
        s.isEnabled = enabled
        s.dialHighlighted = highlighted == .basic(key)
        s.defaultValue = model.defaultValue(key)
        s.doubleValue = itemID.map { model.adjustment(key, for: $0) } ?? model.defaultValue(key)
        s.needsDisplay = true
    }
}
