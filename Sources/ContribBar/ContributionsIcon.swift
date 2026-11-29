import SwiftUI

/// The contributions glyph from the mockups: a 2×2 grid of rounded squares, the diagonal pair full and the other two
/// faded, like contribution levels. It's a 16-unit drawing like the mockups' SVG; `path(in:)` scales it to fill the rect.
/// One shape draws either pair, so the faded pair can be drawn at its own opacity.
struct ContributionsGridGlyph: Shape {
    enum Squares { case full, faded }
    var squares: Squares

    /// The mockups' opacity for the faded pair.
    static let fadedOpacity = 0.55

    func path(in rect: CGRect) -> Path {
        let scaleX = rect.width / 16, scaleY = rect.height / 16
        let origins: [(CGFloat, CGFloat)] = squares == .full ? [(1.5, 1.5), (9, 9)] : [(9, 1.5), (1.5, 9)]
        var path = Path()
        for (x, y) in origins {
            path.addRoundedRect(
                in: CGRect(x: rect.minX + x * scaleX, y: rect.minY + y * scaleY, width: 5.5 * scaleX, height: 5.5 * scaleY),
                cornerSize: CGSize(width: 1.3 * scaleX, height: 1.3 * scaleY))
        }
        return path
    }
}

/// The glyph as a `size`-point icon in the current foreground style, so it dims and tints like an SF Symbol.
/// It's a template image rather than a filled shape: on the header's glass, a shape filled with `.primary` gets the
/// faint fill vibrancy (about a fifth of the ink), while images get the label vibrancy SF Symbols use. The faded
/// pair is drawn into the mask at partial alpha, so it stays relatively faded in every state.
struct ContributionsIcon: View {
    var size: CGFloat = 14

    var body: some View {
        Image(size: CGSize(width: size, height: size)) { context in
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            context.fill(ContributionsGridGlyph(squares: .full).path(in: rect), with: .color(.black))
            context.fill(ContributionsGridGlyph(squares: .faded).path(in: rect),
                         with: .color(.black.opacity(ContributionsGridGlyph.fadedOpacity)))
        }
        .renderingMode(.template)
        .accessibilityHidden(true)
    }
}
