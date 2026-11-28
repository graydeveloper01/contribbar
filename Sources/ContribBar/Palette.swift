import AppKit
import SwiftUI

/// GitHub's contribution greens, with separate light and dark ramps.
enum Palette {
    static func nsColor(_ level: ContributionLevel) -> NSColor {
        let (light, dark): (UInt32, UInt32) = switch level {
        case .none: (0xEBEDF0, 0x2D333B)
        case .first: (0x9BE9A8, 0x0E4429)
        case .second: (0x40C463, 0x006D32)
        case .third: (0x30A14E, 0x26A641)
        case .fourth: (0x216E39, 0x39D353)
        }
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light)
        }
    }
}

/// Contribution colours inside the panel, read from the environment so views share one source.
struct ContributionPalette {
    static let github = ContributionPalette()

    func color(_ level: ContributionLevel) -> Color {
        Color(nsColor: Palette.nsColor(level))
    }

    /// Icons and "more than" highlights.
    var accent: Color { color(.third) }
}

extension EnvironmentValues {
    @Entry var palette: ContributionPalette = .github
}

/// Work-section status colours: GitHub's own, with darker light-mode shades so text stays readable.
enum StatusTone {
    case failure, running, success

    /// Icons and dots.
    var fill: Color {
        switch self {
        case .failure: Palette.dynamic(light: 0xD1242F, dark: 0xF85149)
        case .running: Palette.dynamic(light: 0xBF8700, dark: 0xE3B341)
        case .success: Palette.dynamic(light: 0x1A7F37, dark: 0x2EA043)
        }
    }

    /// Text and chips.
    var text: Color {
        switch self {
        case .failure: Palette.dynamic(light: 0xCF222E, dark: 0xFF7B72)
        case .running: Palette.dynamic(light: 0x9A6700, dark: 0xE3B341)
        case .success: Palette.dynamic(light: 0x1A7F37, dark: 0x56D364)
        }
    }
}

extension Palette {
    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: dynamicNSColor(light: light, dark: dark))
    }

    /// Resolved when drawn, so menu bar images follow the menu bar's own appearance.
    static func dynamicNSColor(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        }
    }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

enum MenuBarIcon {
    /// A row of tiny squares, one per day or week — drawn lazily so colors match the menu bar's appearance.
    static func image(for levels: [ContributionLevel]) -> NSImage {
        let cell: CGFloat = 6, gap: CGFloat = 1.5
        let count = max(levels.count, 1)
        let size = NSSize(width: CGFloat(count) * cell + CGFloat(count - 1) * gap, height: cell)
        let image = NSImage(size: size, flipped: false) { _ in
            for (index, level) in levels.enumerated() {
                let rect = NSRect(x: CGFloat(index) * (cell + gap), y: 0, width: cell, height: cell)
                let fill = level == .none
                    ? NSColor.secondaryLabelColor.withAlphaComponent(0.35)
                    : Palette.nsColor(level)
                fill.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 1.5, yRadius: 1.5).fill()
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
