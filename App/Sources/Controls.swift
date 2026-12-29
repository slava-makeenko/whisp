import AppKit
import SwiftUI

/// Every button in the app: a hover state, a pressed state, a dimmed disabled state.
struct WhispButtonStyle: ButtonStyle {
    enum Kind {
        case regular      // raised capsule
        case prominent    // accent capsule
        case icon         // raised circle
        case quiet        // bare icon, gets a background on hover
        case link         // accent text, gets a background on hover
    }
    let kind: Kind

    func makeBody(configuration: Configuration) -> some View { ButtonBody(configuration: configuration, kind: kind) }

    private struct ButtonBody: View {
        let configuration: Configuration
        let kind: Kind
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        private var pressed: Bool { configuration.isPressed && isEnabled }
        private var active: Bool { hovering && isEnabled }
        private var destructive: Bool { configuration.role == .destructive }
        private var tint: Color { destructive ? Theme.danger : kind == .link ? Theme.accent : Theme.primaryText }

        private var foreground: Color {
            switch kind {
            case .prominent: Theme.onAccent
            case .link:      tint
            case .quiet:     active ? tint : Theme.secondaryText
            default:         destructive && active ? Theme.danger : Theme.primaryText
            }
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: kind == .quiet || kind == .link ? 7 : 99, style: .continuous)
            let square = kind == .icon || kind == .quiet
            configuration.label
                .fontWeight(kind == .prominent ? .semibold : kind == .link ? .medium : nil)
                .foregroundStyle(foreground)
                .padding(.horizontal, square ? 0 : kind == .link ? 8 : 14)
                .frame(minWidth: square ? 28 : nil, minHeight: square ? 28 : 26)
                .background {
                    ZStack {
                        switch kind {
                        case .prominent:      shape.fill(Theme.accent)
                        case .regular, .icon: shape.fill(Theme.controlBG)
                        case .quiet, .link:   EmptyView()
                        }
                        let wash = kind == .prominent ? Color.black : tint
                        shape.fill(wash.opacity(pressed ? 0.25 : active ? 0.13 : 0))
                    }
                }
                .overlay { if kind == .regular || kind == .icon { shape.strokeBorder(Theme.hairlineStrong) } }
                .shadow(color: .black.opacity(square && kind == .quiet || kind == .link ? 0 : 0.11), radius: 1.5, y: 1)
                .contentShape(shape)
                .scaleEffect(pressed && !reduceMotion ? 0.96 : 1)
                .opacity(isEnabled ? 1 : 0.45)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
                .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
        }
    }
}

extension ButtonStyle where Self == WhispButtonStyle {
    static func whisp(_ kind: WhispButtonStyle.Kind = .regular) -> Self { .init(kind: kind) }
}

/// For buttons that draw themselves — tabs, tiles, chips, rows: washes the whole shape on hover and press.
struct HoverButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 8
    /// How far the wash reaches past the label, for rows without padding of their own.
    var outset: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(HoverWash(cornerRadius: cornerRadius, outset: outset, pressed: configuration.isPressed))
    }
}

extension ButtonStyle where Self == HoverButtonStyle {
    static func hover(_ cornerRadius: CGFloat = 8, outset: CGFloat = 0) -> Self { .init(cornerRadius: cornerRadius, outset: outset) }
}

struct HoverWash: ViewModifier {
    var cornerRadius: CGFloat
    var outset: CGFloat = 0
    var pressed = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Theme.primaryText.opacity(!isEnabled ? 0 : pressed ? 0.14 : hovering ? 0.07 : 0))
                    .padding(-outset)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .animation(.easeOut(duration: 0.08), value: pressed)
    }
}

extension View {
    /// Hover feedback for clickable things that aren't buttons (menus, list rows).
    func hoverWash(_ cornerRadius: CGFloat = 8, outset: CGFloat = 0) -> some View {
        modifier(HoverWash(cornerRadius: cornerRadius, outset: outset))
    }
}

/// Selection and hover for rows of a `List(selection:)`, in the palette's accent.
struct ListRowHighlight: View {
    let selected: Bool
    let hovering: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(selected ? Theme.accent.opacity(hovering ? 0.2 : 0.15) : Theme.primaryText.opacity(hovering ? 0.05 : 0))
            .padding(.horizontal, 4)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .background(SystemSelectionRemover())
    }
}

/// `List` also draws the system selection, which would show through as a second highlight.
private struct SystemSelectionRemover: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var view = superview
            while let current = view, !(current is NSTableView) { view = current.superview }
            (view as? NSTableView)?.selectionHighlightStyle = .none
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}

private struct SelectableRow: ViewModifier {
    let selected: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .listRowBackground(ListRowHighlight(selected: selected, hovering: hovering))
    }
}

extension View {
    func selectableRow(selected: Bool) -> some View { modifier(SelectableRow(selected: selected)) }
}
