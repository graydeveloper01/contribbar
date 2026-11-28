import AppKit

/// Draws the menu bar item in Work mode (`MenuBarWork.dc.html`) and the Contributions-mode status glyph
/// (`MenuBar.dc.html`). Images draw lazily, so the ink and colours resolve against the menu bar's appearance.
/// Colour only where the mockup has it: failed (red) and passed (green) PR dots, and "needs you" (blue).
/// Running, queued and no-checks dots, and the Contributions-mode glyph's "ready" check, use the menu bar's ink.
enum WorkMenuBarIcon {
    static let height: CGFloat = 18
    static let dot: CGFloat = 6
    static let dotGap: CGFloat = 2
    static let groupGap: CGFloat = 6
    /// How long one spinner turn takes, as in the panel.
    static let spinPeriod: TimeInterval = 1.1

    static let failure = Palette.dynamicNSColor(light: 0xE5333F, dark: 0xFF453A)
    static let passed = Palette.dynamicNSColor(light: 0x2DA44E, dark: 0x3FB950)
    static let needsYou = Palette.dynamicNSColor(light: 0x0A6CDB, dark: 0x58A6FF)

    private static var font: NSFont { NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular) }
    private static var smallFont: NSFont { NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium) }

    // MARK: Work mode

    /// `state` nil: Work isn't ready (or hasn't loaded), so just the pull request icon.
    /// `spin` is the spinner's angle in turns (0..<1).
    static func image(for state: WorkMenuBarState?, spin: Double) -> NSImage {
        enum Piece {
            case prIcon, dots([WorkMenuBarState.Dot]), deployArrow, text(String, small: Bool, blue: Bool), separator, needsYouIcon
        }
        var pieces: [(Piece, gapBefore: CGFloat)] = [(.prIcon, 0)]
        if let state {
            if !state.dots.isEmpty { pieces.append((.dots(state.dots), 5)) }
            if let countdown = state.countdown {
                if countdown.kind == .deploy { pieces.append((.deployArrow, groupGap)) }
                pieces.append((.text(countdown.text, small: false, blue: false), countdown.kind == .deploy ? 1 : groupGap))
            }
            if state.others > 0 { pieces.append((.text("+\(state.others)", small: true, blue: false), 3)) }
            if state.needsYou > 0 {
                pieces.append((.separator, groupGap))
                pieces.append((.needsYouIcon, groupGap))
                pieces.append((.text("\(state.needsYou)", small: false, blue: true), 3))
            }
        }

        func attributed(_ text: String, small: Bool, blue: Bool) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .font: small ? smallFont : font,
                .foregroundColor: blue ? needsYou : small ? NSColor.labelColor.withAlphaComponent(0.6) : NSColor.labelColor,
            ])
        }
        func width(_ piece: Piece) -> CGFloat {
            switch piece {
            case .prIcon: 13
            case .dots(let dots): CGFloat(dots.count) * dot + CGFloat(dots.count - 1) * dotGap
            case .deployArrow: 9
            case .text(let text, let small, let blue): ceil(attributed(text, small: small, blue: blue).size().width)
            case .separator: 1
            case .needsYouIcon: 10
            }
        }

        let total = pieces.reduce(0) { $0 + $1.gapBefore + width($1.0) }
        let image = NSImage(size: NSSize(width: max(total, 1), height: height), flipped: false) { _ in
            var x: CGFloat = 0
            let midY = height / 2
            for (piece, gap) in pieces {
                x += gap
                let w = width(piece)
                switch piece {
                case .prIcon:
                    drawPullRequestIcon(in: NSRect(x: x, y: midY - 6.5, width: 13, height: 13))
                case .dots(let dots):
                    for (index, item) in dots.enumerated() {
                        let rect = NSRect(x: x + CGFloat(index) * (dot + dotGap), y: midY - dot / 2, width: dot, height: dot)
                        drawDot(item, in: rect, spin: spin)
                    }
                case .deployArrow:
                    drawDeployArrow(in: NSRect(x: x, y: midY - 4.5, width: 9, height: 9))
                case .text(let text, let small, let blue):
                    let string = attributed(text, small: small, blue: blue)
                    let size = string.size()
                    string.draw(at: NSPoint(x: x, y: midY - size.height / 2))
                case .separator:
                    NSColor.labelColor.withAlphaComponent(0.3).setFill()
                    NSRect(x: x, y: midY - 5.5, width: 1, height: 11).fill()
                case .needsYouIcon:
                    drawNeedsYou(in: NSRect(x: x, y: midY - 5, width: 10, height: 10), color: needsYou)
                }
                x += w
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    // MARK: Contributions mode

    /// The 10pt glyph after the contribution count.
    static func glyph(_ glyph: ContributionsGlyph, spin: Double) -> NSImage {
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            switch glyph {
            case .failed:
                failure.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            case .needsYou:
                drawNeedsYou(in: rect, color: needsYou)
            case .running:
                drawSpinner(in: rect.insetBy(dx: 1.2, dy: 1.2), lineWidth: 1.5, spin: spin)
            case .ready:
                let check = NSBezierPath()
                check.move(to: NSPoint(x: 1.8, y: 10 - 5.3))
                check.line(to: NSPoint(x: 3.9, y: 10 - 7.4))
                check.line(to: NSPoint(x: 8.3, y: 10 - 2.8))
                check.lineWidth = 1.6
                check.lineCapStyle = .round
                check.lineJoinStyle = .round
                NSColor.labelColor.setStroke()
                check.stroke()
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = glyph.summary
        return image
    }

    // MARK: Pieces

    private static func drawDot(_ item: WorkMenuBarState.Dot, in rect: NSRect, spin: Double) {
        let ink = NSColor.labelColor
        let color = switch item.status {
        case .failed: failure
        case .passed: passed
        case .running, .pending, .none: ink
        }
        if item.halo {
            color.withAlphaComponent(0.3).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: -1.5, dy: -1.5)).fill()
        }
        switch item.status {
        case .failed, .passed:
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
        case .running:
            drawSpinner(in: rect.insetBy(dx: 0.65, dy: 0.65), lineWidth: 1.3, spin: spin)
        case .pending:
            // Queued or waiting: a still, faint ring with a short arc, like a paused spinner.
            drawSpinner(in: rect.insetBy(dx: 0.65, dy: 0.65), lineWidth: 1.3, spin: 0, arcAlpha: 0.55)
        case .none:
            // No checks: a small, thin, faint ring, so it can't pass for a spinner at menu bar size.
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 1.4, dy: 1.4))
            ring.lineWidth = 0.9
            ink.withAlphaComponent(0.45).setStroke()
            ring.stroke()
        }
    }

    /// A faint ring with a quarter arc, rotated `spin` turns clockwise from 12 o'clock.
    private static func drawSpinner(in rect: NSRect, lineWidth: CGFloat, spin: Double, arcAlpha: CGFloat = 1) {
        let ink = NSColor.labelColor
        let ring = NSBezierPath(ovalIn: rect)
        ring.lineWidth = lineWidth
        ink.withAlphaComponent(0.25).setStroke()
        ring.stroke()
        let start = 90 - spin * 360
        let arc = NSBezierPath()
        arc.appendArc(withCenter: NSPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2,
                      startAngle: start, endAngle: start - 90, clockwise: true)
        arc.lineWidth = lineWidth
        arc.lineCapStyle = .round
        ink.withAlphaComponent(arcAlpha).setStroke()
        arc.stroke()
    }

    /// Blue ring with a dot: something waits on you.
    private static func drawNeedsYou(in rect: NSRect, color: NSColor) {
        let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.9, dy: 0.9))
        ring.lineWidth = 1.3
        color.setStroke()
        ring.stroke()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: rect.midX - 1.7, y: rect.midY - 1.7, width: 3.4, height: 3.4)).fill()
    }

    /// ⇡ before a deploy's countdown.
    private static func drawDeployArrow(in rect: NSRect) {
        let scale = rect.width / 12
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: rect.minX + x * scale, y: rect.maxY - y * scale) }
        let path = NSBezierPath()
        path.move(to: point(6, 10.5)); path.line(to: point(6, 2.5))
        path.move(to: point(2.8, 5.6)); path.line(to: point(6, 2.4)); path.line(to: point(9.2, 5.6))
        path.lineWidth = 1.5 * scale
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.labelColor.setStroke()
        path.stroke()
    }

    /// The pull request glyph from the mockups (a 16-unit drawing, scaled into `rect`).
    private static func drawPullRequestIcon(in rect: NSRect) {
        let scale = rect.width / 16
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: rect.minX + x * scale, y: rect.maxY - y * scale) }
        func circle(_ x: CGFloat, _ y: CGFloat) -> NSBezierPath {
            let r = 1.7 * scale
            let c = point(x, y)
            return NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        }
        let path = NSBezierPath()
        path.append(circle(4, 3.5))
        path.append(circle(4, 12.5))
        path.append(circle(12, 12.5))
        path.move(to: point(4, 5.2)); path.line(to: point(4, 10.8))
        // Right branch: up from the bottom-right circle, round the corner, left to the arrow.
        path.move(to: point(12, 10.8)); path.line(to: point(12, 6.5))
        path.appendArc(from: point(12, 4.5), to: point(10, 4.5), radius: 2 * scale)
        path.line(to: point(7.2, 4.5))
        path.move(to: point(8.8, 2.8)); path.line(to: point(7.2, 4.5)); path.line(to: point(8.8, 6.2))
        path.lineWidth = 1.6 * scale
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.labelColor.setStroke()
        path.stroke()
    }
}
