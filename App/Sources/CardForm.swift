import SwiftUI

/// Grouped form in the app palette: bordered `surface` cards on the window background.
/// The system `.grouped` style draws its own grey cards and can't be recoloured on macOS.
struct CardFormStyle: FormStyle {
    var rowHeight: CGFloat = 54

    func makeBody(configuration: Configuration) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(sections: configuration.content) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        if !section.header.isEmpty {
                            section.header
                                .font(.body.weight(.semibold))
                                .padding(.horizontal, 14)
                        }
                        card(section.content)
                        if !section.footer.isEmpty {
                            section.footer
                                .font(.callout)
                                .foregroundStyle(Theme.secondaryText)
                                .padding(.horizontal, 14)
                        }
                    }
                }
            }
            .padding(24)
        }
        .foregroundStyle(Theme.primaryText)
        .background(Theme.windowBG)
        .labeledContentStyle(CardRowStyle())
        .toggleStyle(CardToggleStyle())
    }

    private func card(_ rows: SubviewsCollection) -> some View {
        VStack(spacing: 0) {
            ForEach(subviews: rows) { row in
                if row.id != rows.first?.id {
                    Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, 14)
                }
                row
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .frame(minHeight: rowHeight)
            }
        }
        .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline) }
    }
}

extension FormStyle where Self == CardFormStyle {
    static var cards: CardFormStyle { .init() }
}

/// Title with small captions under it on the left, the control centred on the right.
private struct CardRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Group(subviews: configuration.label) { lines in
                    ForEach(lines) { line in
                        if line.id == lines.first?.id {
                            line
                        } else {
                            line.font(.subheadline).foregroundStyle(Theme.secondaryText)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            configuration.content
                .labelsHidden()
                .buttonStyle(.plain)   // menu pickers: plain text and chevrons
                .tint(Theme.primaryText)
                .layoutPriority(1)
        }
    }
}

private struct CardToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        LabeledContent {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
                .tint(Theme.accent)
                .controlSize(.small)
        } label: {
            configuration.label
        }
    }
}

/// Capsule segmented control with a raised `surface` selection.
struct CapsuleSegments<Value: Hashable>: View {
    let options: [(value: Value, title: LocalizedStringKey)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let selected = selection == option.value
                Button { selection = option.value } label: {
                    Text(option.title)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 23)
                        .background {
                            if selected {
                                Capsule().fill(Theme.cardBG).shadow(color: .black.opacity(0.11), radius: 1.5, y: 1)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Theme.primaryText.opacity(0.07), in: Capsule())
        .frame(minWidth: 252)
        .fixedSize()
    }
}

/// Bordered text field that stays visible on a white card; the border turns accent while focused.
private struct CardField: ViewModifier {
    let width: CGFloat
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        content
            .textFieldStyle(.plain)
            .focused($focused)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(width: width)
            .frame(minHeight: 26)
            .background(Theme.windowBG.opacity(0.5), in: shape)
            .overlay { shape.strokeBorder(focused ? Theme.accent : Theme.hairlineStrong) }
    }
}

extension View {
    func cardField(width: CGFloat) -> some View { modifier(CardField(width: width)) }
}

/// Capsule buttons: raised by default, accent-filled when prominent, round for a single icon.
struct WhispButtonStyle: ButtonStyle {
    enum Kind { case regular, prominent, icon }
    let kind: Kind
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(kind == .prominent ? .semibold : .regular)
            .foregroundStyle(kind == .prominent ? Theme.onAccent : Theme.primaryText)
            .padding(.horizontal, kind == .icon ? 0 : 14)
            .frame(minWidth: kind == .icon ? 28 : nil, minHeight: kind == .icon ? 28 : 26)
            .background(kind == .prominent ? Theme.accent : Theme.controlBG, in: Capsule())
            .overlay { if kind != .prominent { Capsule().strokeBorder(Theme.hairlineStrong) } }
            .shadow(color: .black.opacity(0.11), radius: 1.5, y: 1)
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
    }
}

extension ButtonStyle where Self == WhispButtonStyle {
    static func whisp(_ kind: WhispButtonStyle.Kind = .regular) -> Self { .init(kind: kind) }
}
