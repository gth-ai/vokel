import SwiftUI

/// Official Acadie Intelligent Inc. Brand Kit V2 "Nœud tressé" vector mark.
/// Exact cubic Bézier geometry from `brand-kit/01-mark/mark-color.svg`:
/// - Vertical arcs: Amber (`#D4A853` / `#C49A3C`)
/// - Horizontal arcs: Teal (`#3B82C4` / `#2B6FA0`)
/// - Stroke only, round line caps, zero fill, zero shadows/gradients, 1/4 clear space built in.
struct AcadieMarkView: View {
    var size: CGFloat = 28

    var body: some View {
        Canvas { context, canvasSize in
            let s = min(canvasSize.width, canvasSize.height)
            let ox = (canvasSize.width - s) / 2
            let oy = (canvasSize.height - s) / 2

            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + (x / 100.0) * s, y: oy + (y / 100.0) * s)
            }

            let lineWidth = max(1.5, s * 0.055)
            let style = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)

            var amber = Path()
            amber.move(to: pt(16, 20))
            amber.addCurve(to: pt(16, 80), control1: pt(40, 40), control2: pt(40, 60))
            amber.move(to: pt(84, 20))
            amber.addCurve(to: pt(84, 80), control1: pt(60, 40), control2: pt(60, 60))

            var teal = Path()
            teal.move(to: pt(16, 20))
            teal.addCurve(to: pt(84, 20), control1: pt(40, 40), control2: pt(60, 40))
            teal.move(to: pt(16, 80))
            teal.addCurve(to: pt(84, 80), control1: pt(40, 60), control2: pt(60, 60))

            context.stroke(amber, with: .color(DesignTokens.Colors.brandMarkAmber), style: style)
            context.stroke(teal, with: .color(DesignTokens.Colors.brandMarkTeal), style: style)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
