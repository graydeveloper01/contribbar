import AppKit
import SwiftUI

/// The pull request glyph from the mockups: two stacked circles joined by a line, and a third circle whose branch
/// bends up and left into an arrowhead. SF Symbols has no pull request icon (`arrow.triangle.pull` reads as a stick
/// with an arrow at small sizes), so the panel and the menu bar both draw this one shape.
/// It's a 16-unit drawing with y pointing down, like the mockups' SVG; `path(in:)` scales it to fill the rect.
struct PullRequestGlyph: Shape {
    /// The mockups' stroke width, in the drawing's 16 units.
    static let lineWidth: CGFloat = 1.5

    func path(in rect: CGRect) -> Path {
        Path(Self.cgPath(in: rect))
    }

    /// The outline scaled into `rect`. `flipped` mirrors it vertically, for AppKit's y-up drawing.
    static func cgPath(in rect: CGRect, flipped: Bool = false) -> CGPath {
        let path = CGMutablePath()
        for (x, y) in [(4.0, 3.5), (4, 12.5), (12, 12.5)] {
            path.addEllipse(in: CGRect(x: x - 1.7, y: y - 1.7, width: 3.4, height: 3.4))
        }
        path.move(to: CGPoint(x: 4, y: 5.2)); path.addLine(to: CGPoint(x: 4, y: 10.8))
        // Right branch: up from the bottom-right circle, round the corner, left to the arrow.
        path.move(to: CGPoint(x: 12, y: 10.8)); path.addLine(to: CGPoint(x: 12, y: 6.5))
        path.addArc(tangent1End: CGPoint(x: 12, y: 4.5), tangent2End: CGPoint(x: 10, y: 4.5), radius: 2)
        path.addLine(to: CGPoint(x: 7.2, y: 4.5))
        path.move(to: CGPoint(x: 8.8, y: 2.8)); path.addLine(to: CGPoint(x: 7.2, y: 4.5)); path.addLine(to: CGPoint(x: 8.8, y: 6.2))

        let scaleX = rect.width / 16, scaleY = rect.height / 16
        var transform = flipped
            ? CGAffineTransform(a: scaleX, b: 0, c: 0, d: -scaleY, tx: rect.minX, ty: rect.maxY)
            : CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY, tx: rect.minX, ty: rect.minY)
        return path.copy(using: &transform) ?? path
    }

    /// Strokes the glyph into `rect` in the current AppKit context. `lineWidth` is in the drawing's 16 units.
    static func draw(in rect: NSRect, color: NSColor, lineWidth: CGFloat = lineWidth) {
        let path = NSBezierPath(cgPath: cgPath(in: rect, flipped: true))
        path.lineWidth = lineWidth * rect.width / 16
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }
}

/// The glyph as a `size`-point icon in the current foreground style, so it dims and tints like an SF Symbol.
struct PullRequestIcon: View {
    var size: CGFloat = 14

    var body: some View {
        PullRequestGlyph()
            .stroke(style: StrokeStyle(lineWidth: PullRequestGlyph.lineWidth * size / 16, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
