import SwiftUI

/// Общие отступы и фон для отдельных карточек и групп строк.
enum Card {
    static let radius: CGFloat = 12
    static let inset: CGFloat = 14
    static let iconWidth: CGFloat = 30
    static let textInset = inset + iconWidth + 12
}

extension View {
    func settingsCard() -> some View {
        modifier(CardSurface())
    }

    func settingsRow() -> some View {
        frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .padding(.horizontal, Card.inset).padding(.vertical, 9)
    }

    func settingsHeading() -> some View {
        font(.title3.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct CardSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Card.radius, style: .continuous)
        content
            .background(scheme == .dark ? Color.primary.opacity(0.055) : Color(nsColor: .textBackgroundColor), in: shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.35 : 0.1))
                    .allowsHitTesting(false)
            }
    }
}

struct SettingsIcon: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: Card.iconWidth)
            .accessibilityHidden(true)
    }
}

struct EmptyList: View {
    let title: String
    let symbol: String
    let hint: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title).font(.headline)
            Text(hint).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 370)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(28)
        .settingsCard()
        .accessibilityElement(children: .combine)
    }
}

/// Для мелкого текста и символов системные цвета заливки слишком светлые на белом.
enum StatusInk {
    static let green = adaptive(0x127342, 0x63DA91)
    static let orange = adaptive(0x995000, 0xFFBC64)
    static let red = adaptive(0xBD2D28, 0xFF8580)
    static let purple = adaptive(0x8239A8, 0xD6A0FF)

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
}
