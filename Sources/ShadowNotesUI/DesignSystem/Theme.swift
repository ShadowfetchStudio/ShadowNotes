import SwiftUI
import AppKit

/// Shadowfetch Studio visual language: graphite and warm gold in the dark, ivory paper and clean ink in the light.
/// Every color is dynamic, so views never branch on appearance themselves.
public enum Theme {
    struct Swatch {
        let light: UInt32
        let dark: UInt32
        let lightHC: UInt32
        let darkHC: UInt32

        func resolve(isDark: Bool, increasedContrast: Bool) -> NSColor {
            let hex = isDark ? (increasedContrast ? darkHC : dark) : (increasedContrast ? lightHC : light)
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }

        var color: NSColor {
            NSColor(name: nil) { appearance in
                let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                let high = [NSAppearance.Name.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
                            .accessibilityHighContrastVibrantLight, .accessibilityHighContrastVibrantDark].contains(appearance.name)
                return resolve(isDark: dark, increasedContrast: high)
            }
        }
    }

    enum Variants {
        static let accent = Swatch(light: 0x7A5514, dark: 0xE5BD76, lightHC: 0x573B08, darkHC: 0xF4D89F)
        static let highlightedLink = Swatch(light: 0x573B08, dark: 0xF4D89F, lightHC: 0x382404, darkHC: 0xFFF4D5)
        static let gold = Swatch(light: 0x9E6E1A, dark: 0xE5BD76, lightHC: 0x7A5514, darkHC: 0xF4D89F)
        static let ink = Swatch(light: 0x1E2026, dark: 0xEAE6DD, lightHC: 0x000000, darkHC: 0xFFFFFF)
        static let secondaryInk = Swatch(light: 0x4F4B44, dark: 0xB8B4AA, lightHC: 0x2B2924, darkHC: 0xE0DCD2)
        static let tertiaryInk = Swatch(light: 0x645F57, dark: 0xA09C93, lightHC: 0x3D3A34, darkHC: 0xC9C5BC)
        static let separator = Swatch(light: 0xDEDDD9, dark: 0x37383D, lightHC: 0x8C877C, darkHC: 0x77746D)
    }

    static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        Swatch(light: light, dark: dark, lightHC: light, darkHC: dark).color
    }

    public enum NS {
        /// Interactive accent. Warm gold on graphite; a deep bronze on ivory so it stays readable (≥ 4.5:1).
        public static let accent = Variants.accent.color
        /// Decorative gold for fills and marks that do not carry text; darkened in light mode to meet 3:1 UI contrast.
        public static let gold = Variants.gold.color
        public static let paper = dynamic(light: 0xFFFDF9, dark: 0x191A1E)
        public static let sidebar = dynamic(light: 0xF1EFEB, dark: 0x151619)
        public static let list = dynamic(light: 0xF8F7F4, dark: 0x1C1D21)
        public static let card = dynamic(light: 0xFFFFFF, dark: 0x1E2026)
        public static let ink = Variants.ink.color
        public static let secondaryInk = Variants.secondaryInk.color
        public static let tertiaryInk = Variants.tertiaryInk.color
        public static let separator = Variants.separator.color
        public static let highlight = dynamic(light: 0xFBE5A0, dark: 0x6A5220)
        static let highlightedLink = Variants.highlightedLink.color
        public static let codeBackground = dynamic(light: 0xF0EBDF, dark: 0x22242A)
        public static let selection = dynamic(light: 0xEADFC4, dark: 0x3A3324)
        public static let danger = dynamic(light: 0xA3302A, dark: 0xF08A80)
        public static let success = dynamic(light: 0x2A6336, dark: 0x8BCB95)
        public static let canvas = dynamic(light: 0xF6F2E8, dark: 0x131417)
        public static let canvasDot = dynamic(light: 0xD9D2C0, dark: 0x2C2E35)
    }

    public static let accent = Color(nsColor: NS.accent)
    public static let gold = Color(nsColor: NS.gold)
    public static let paper = Color(nsColor: NS.paper)
    public static let sidebar = Color(nsColor: NS.sidebar)
    public static let list = Color(nsColor: NS.list)
    public static let card = Color(nsColor: NS.card)
    public static let ink = Color(nsColor: NS.ink)
    public static let secondaryInk = Color(nsColor: NS.secondaryInk)
    public static let tertiaryInk = Color(nsColor: NS.tertiaryInk)
    public static let separator = Color(nsColor: NS.separator)
    public static let highlight = Color(nsColor: NS.highlight)
    public static let codeBackground = Color(nsColor: NS.codeBackground)
    public static let selection = Color(nsColor: NS.selection)
    public static let danger = Color(nsColor: NS.danger)
    public static let success = Color(nsColor: NS.success)
    public static let canvas = Color(nsColor: NS.canvas)

    /// Board card styles, keyed by `BoardPalette.keys`. Every text, secondary text and accent token meets WCAG AA ≥ 4.5:1 on its fill.
    public struct CardStyle {
        public let fill: NSColor
        public let stroke: NSColor
        public let text: NSColor
        public let secondaryText: NSColor
        public let accent: NSColor
    }

    public static func cardStyle(_ key: String) -> CardStyle {
        switch key {
        case "gold":
            return CardStyle(fill: dynamic(light: 0xFBEBC2, dark: 0x4A3B1C),
                             stroke: dynamic(light: 0xD9B25C, dark: 0xA88945),
                             text: NS.ink,
                             secondaryText: dynamic(light: 0x524E47, dark: 0xCFCAC0),
                             accent: dynamic(light: 0x7A5514, dark: 0xF0CC88))
        case "sage":
            return CardStyle(fill: dynamic(light: 0xDDEBD9, dark: 0x25382A),
                             stroke: dynamic(light: 0x9DBF97, dark: 0x4E7A58),
                             text: NS.ink,
                             secondaryText: dynamic(light: 0x454D44, dark: 0xB8C4B9),
                             accent: dynamic(light: 0x2F5E38, dark: 0xE5BD76))
        case "sky":
            return CardStyle(fill: dynamic(light: 0xD9E8F5, dark: 0x1F3344),
                             stroke: dynamic(light: 0x93B7D6, dark: 0x47708F),
                             text: NS.ink,
                             secondaryText: dynamic(light: 0x3E4C59, dark: 0xB5C4D1),
                             accent: dynamic(light: 0x29567A, dark: 0xE5BD76))
        case "rose":
            return CardStyle(fill: dynamic(light: 0xF6DDDA, dark: 0x45282A),
                             stroke: dynamic(light: 0xDDA39E, dark: 0x8C5257),
                             text: NS.ink,
                             secondaryText: dynamic(light: 0x574443, dark: 0xD4BFC0),
                             accent: dynamic(light: 0x8F2D27, dark: 0xF0CC88))
        case "graphite":
            return CardStyle(fill: dynamic(light: 0x2A2C33, dark: 0x0C0D10),
                             stroke: dynamic(light: 0x1E2026, dark: 0x4A4D57),
                             text: dynamic(light: 0xF3EFE6, dark: 0xEAE6DD),
                             secondaryText: dynamic(light: 0xC6C2B8, dark: 0xB4B0A6),
                             accent: dynamic(light: 0xE5BD76, dark: 0xE5BD76))
        default:
            return CardStyle(fill: NS.card, stroke: NS.separator, text: NS.ink, secondaryText: NS.secondaryInk, accent: NS.accent)
        }
    }

    // MARK: Typography

    public enum Font {
        public static func serif(_ size: CGFloat, weight: NSFont.Weight = .semibold) -> NSFont {
            let base = NSFont.systemFont(ofSize: size, weight: weight)
            if let d = base.fontDescriptor.withDesign(.serif), let f = NSFont(descriptor: d, size: size) { return f }
            return base
        }
        public static let bodySize: CGFloat = 15
        public static func body(scale: CGFloat = 1) -> NSFont { .systemFont(ofSize: bodySize * scale) }
        public static func mono(_ size: CGFloat = 13.5) -> NSFont { .monospacedSystemFont(ofSize: size, weight: .regular) }
    }

    public static let titleFont = SwiftUI.Font.system(size: 28, weight: .bold)
    public static let cornerRadius: CGFloat = 12
    public static let textColumnWidth: CGFloat = 760
    public static let expandedTextColumnWidth: CGFloat = 1260
}

public extension View {
    /// Quiet uppercase section label used in the sidebar and settings.
    func sectionLabelStyle() -> some View {
        self.font(.system(size: 11, weight: .semibold)).tracking(0.6).foregroundStyle(Theme.tertiaryInk).textCase(.uppercase)
    }

    /// Respects Reduce Motion: animations collapse to instant changes.
    func calmAnimation<V: Equatable>(_ value: V) -> some View { modifier(CalmAnimation(value: value)) }
}

private struct CalmAnimation<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: V
    func body(content: Content) -> some View { content.animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: value) }
}

/// A small pill with an icon and text; status is never conveyed by color alone.
public struct StatusPill: View {
    let symbol: String, text: String, tint: Color
    public init(symbol: String, text: String, tint: Color = Theme.secondaryInk) { self.symbol = symbol; self.text = text; self.tint = tint }
    public var body: some View {
        HStack(spacing: 4) { Image(systemName: symbol).imageScale(.small); Text(text) }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(tint.opacity(0.12)))
            .accessibilityElement(children: .combine)
    }
}

/// Friendly empty state: one icon, one sentence, at most one action.
public struct EmptyStateView: View {
    let symbol: String, title: String, message: String
    var actionTitle: String?
    var action: (() -> Void)?
    public init(symbol: String, title: String, message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.symbol = symbol; self.title = title; self.message = message; self.actionTitle = actionTitle; self.action = action
    }
    public var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 34, weight: .light)).foregroundStyle(Theme.gold).accessibilityHidden(true)
            Text(title).font(.system(size: 17, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
            Text(message).font(.system(size: 13)).foregroundStyle(Theme.secondaryInk).multilineTextAlignment(.center).frame(maxWidth: 320)
            if let actionTitle, let action { Button(actionTitle, action: action).controlSize(.large).padding(.top, 4) }
        }
        .padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
