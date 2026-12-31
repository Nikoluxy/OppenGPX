import SwiftUI

extension Path {
    /// A smooth path through `points`: quadratic curves between segment midpoints, which rounds the
    /// jitter of raw pointer input without lagging behind the pointer.
    init(smoothing points: [CGPoint]) {
        self.init()
        guard let first = points.first else { return }
        move(to: first)
        guard points.count > 2 else {
            if let last = points.last, points.count == 2 { addLine(to: last) }
            return
        }
        for index in 1..<(points.count - 1) {
            let current = points[index], next = points[index + 1]
            addQuadCurve(to: CGPoint(x: (current.x + next.x) / 2, y: (current.y + next.y) / 2), control: current)
        }
        addLine(to: points[points.count - 1])
    }
}

extension ShapePoint {
    /// This board point (0...1, y down) in a view of `size`.
    func viewPoint(in size: CGSize) -> CGPoint {
        CGPoint(x: x * size.width, y: y * size.height)
    }
}

/// Draws strokes (board coordinates) into a view-sized region of a GraphicsContext.
enum StrokeDrawing {
    /// `smooth` rounds the jitter of freehand input; exact outlines (templates, the matcher preview)
    /// are drawn as straight polylines so their corners stay sharp.
    static func draw(_ strokes: [[ShapePoint]], in context: inout GraphicsContext, size: CGSize,
                     color: Color, lineWidth: CGFloat, dash: [CGFloat] = [], smooth: Bool = false) {
        let style = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round, dash: dash)
        for stroke in strokes where stroke.count >= 2 {
            let points = stroke.map { $0.viewPoint(in: size) }
            var path = Path()
            if smooth {
                path = Path(smoothing: points)
            } else {
                path.addLines(points)
            }
            context.stroke(path, with: .color(color), style: style)
        }
    }
}

/// A small static picture of strokes, fitted to their bounding box (template buttons, result summary).
struct StrokeThumbnail: View {
    let strokes: [[ShapePoint]]
    var color: Color = AppTheme.textPrimary
    var lineWidth: CGFloat = 2
    var inset: CGFloat = 0.14

    var body: some View {
        Canvas { context, size in
            let points = strokes.flatMap { $0 }
            guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
                  let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return }
            let side = max(maxX - minX, maxY - minY, 1e-9)
            let fitted = (1 - 2 * inset) / side
            let centered = strokes.map { stroke in
                stroke.map { ShapePoint(x: 0.5 + ($0.x - (minX + maxX) / 2) * fitted,
                                        y: 0.5 + ($0.y - (minY + maxY) / 2) * fitted) }
            }
            StrokeDrawing.draw(centered, in: &context, size: size, color: color, lineWidth: lineWidth)
        }
        .accessibilityHidden(true)
    }
}
