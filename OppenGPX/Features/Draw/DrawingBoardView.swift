import SwiftUI

/// The square drawing board. Pointer input becomes strokes in normalised 0...1 board coordinates,
/// so resizing the window rescales the picture without distorting it. The whole board is
/// hit-testable (also where nothing is drawn yet).
struct DrawingBoardView: View {
    let drawing: DrawingModel

    var body: some View {
        // Read observable state here so every change (a new point, undo, a toggle) redraws the canvas.
        let strokes = drawing.strokes
        let active = drawing.activeStroke
        let preview = drawing.showsPreview ? drawing.previewPolylines : []
        let isEmpty = !drawing.hasContent
        let smooth = drawing.template == nil
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                    .fill(AppTheme.card)
                Canvas { context, size in
                    drawGrid(in: &context, size: size)
                    let width = max(3, size.width * 0.009)
                    if !preview.isEmpty {
                        StrokeDrawing.draw(preview, in: &context, size: size, color: AppTheme.previewInk,
                                           lineWidth: max(2, width * 0.55), dash: [6, 5])
                    }
                    StrokeDrawing.draw(strokes + [active], in: &context, size: size,
                                       color: AppTheme.drawingInk, lineWidth: width, smooth: smooth)
                }
                if isEmpty {
                    Text("draw.placeholder")
                        .font(.title3)
                        .foregroundStyle(AppTheme.textSecondary)
                        .allowsHitTesting(false)
                }
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            if !drawing.isDrawing {
                                drawing.beginStroke(at: boardPoint(value.startLocation, in: size))
                            }
                            drawing.extendStroke(to: boardPoint(value.location, in: size))
                        }
                        .onEnded { value in
                            drawing.endStroke(at: boardPoint(value.location, in: size))
                        })
            }
            .overlay {
                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                    .strokeBorder(AppTheme.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .debugProbeBoard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("draw.canvas.a11y"))
        .accessibilityHint(Text("draw.canvas.hint"))
    }

    private func boardPoint(_ location: CGPoint, in size: CGSize) -> ShapePoint {
        guard size.width > 0, size.height > 0 else { return ShapePoint(x: 0, y: 0) }
        return ShapePoint(x: Double(location.x / size.width), y: Double(location.y / size.height))
    }

    private func drawGrid(in context: inout GraphicsContext, size: CGSize) {
        var grid = Path()
        for step in 1..<4 {
            let fraction = CGFloat(step) / 4
            grid.move(to: CGPoint(x: size.width * fraction, y: 0))
            grid.addLine(to: CGPoint(x: size.width * fraction, y: size.height))
            grid.move(to: CGPoint(x: 0, y: size.height * fraction))
            grid.addLine(to: CGPoint(x: size.width, y: size.height * fraction))
        }
        context.stroke(grid, with: .color(AppTheme.boardGrid), lineWidth: 1)
    }
}
