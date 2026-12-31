import SwiftUI

/// The Write mode of step 2: the text field with its character limit, the preview of the path that will be
/// searched (start, end and dashed connectors marked) and the reason when the text cannot be used.
struct WriteBoardView: View {
    @Bindable var writing: TextModel
    @FocusState private var isFieldFocused: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: AppTheme.Spacing.small + 4) {
            field
            TextPreviewBoard(preview: writing.preview, text: writing.textShape?.path.text)
            legend
            notice
            problemLine
        }
        .onAppear { isFieldFocused = true }
    }

    private var field: some View {
        HStack(spacing: AppTheme.Spacing.small) {
            TextField(text: $writing.text, prompt: Text("write.field.prompt")) {
                Text("write.field.label")
            }
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.title2)
            .autocorrectionDisabled()
            .focused($isFieldFocused)
            .accessibilityLabel(Text("write.field.label"))
            Text(verbatim: counterText)
                .font(.callout.monospacedDigit())
                .foregroundStyle(writing.characterCount > TextModel.maximumLength ? AppTheme.warning : AppTheme.textSecondary)
                .frame(minWidth: 44, alignment: .trailing)
                .accessibilityLabel(Text(verbatim: L10n(locale: locale).string(
                    "write.counter.a11y", arguments: [.count(writing.characterCount), .count(TextModel.maximumLength)])))
            Button {
                isFieldFocused = false      // ends the field's own editing history before the text changes
                writing.clear()
                isFieldFocused = true
            } label: {
                Image(systemName: "trash")
                    .frame(width: 22, height: 22)
            }
            .disabled(!writing.hasContent)
            .help(Text("write.action.clear"))
            .accessibilityLabel(Text("write.action.clear"))
        }
    }

    private var counterText: String { "\(writing.characterCount)/\(TextModel.maximumLength)" }

    private var legend: some View {
        HStack(spacing: AppTheme.Spacing.medium) {
            legendItem("write.legend.letters") {
                Capsule().fill(AppTheme.drawingInk).frame(width: 18, height: 4)
            }
            legendItem("write.legend.connectors") {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 2))
                    path.addLine(to: CGPoint(x: 18, y: 2))
                }
                .stroke(AppTheme.previewInk, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                .frame(width: 18, height: 4)
            }
            legendItem("write.legend.start") {
                Circle().fill(AppTheme.routeStart).frame(width: 10, height: 10)
            }
            legendItem("write.legend.end") {
                Rectangle().fill(AppTheme.textPrimary).frame(width: 10, height: 10)
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(AppTheme.textSecondary)
    }

    private func legendItem(_ key: LocalizedStringKey, @ViewBuilder symbol: () -> some View) -> some View {
        HStack(spacing: 5) {
            symbol().accessibilityHidden(true)
            Text(key)
        }
        .accessibilityElement(children: .combine)
    }

    /// Always shown: what to expect from a routed word.
    private var notice: some View {
        Label("write.notice", systemImage: "info.circle")
            .font(.caption)
            .foregroundStyle(AppTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Reserved height, like the drawing's validation line.
    private var problemLine: some View {
        Group {
            if let problem = writing.problem {
                Label {
                    MessageText(message: problem)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(AppTheme.warning)
            } else {
                Color.clear.frame(height: 1)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
    }
}

/// The text path fitted to the board: letters solid, connectors dashed, start a dot, end a square.
struct TextPreviewBoard: View {
    let preview: TextPreview?
    let text: String?
    @Environment(\.locale) private var locale

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                .fill(AppTheme.card)
            if let preview {
                Canvas { context, size in
                    draw(preview, in: &context, size: size)
                }
            } else {
                Text("write.empty")
                    .font(.title3)
                    .foregroundStyle(AppTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(AppTheme.Spacing.large)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                .strokeBorder(AppTheme.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityDescription))
    }

    private var accessibilityDescription: String {
        let l10n = L10n(locale: locale)
        guard let text else { return l10n.string("write.empty") }
        return l10n.string("write.preview.a11y", arguments: [.text(text)])
    }

    private func draw(_ preview: TextPreview, in context: inout GraphicsContext, size: CGSize) {
        let margin: CGFloat = 32
        let width = max(preview.width, 1), height = max(preview.height, 1)
        // A single narrow letter is not blown up beyond what an eight-unit tall word would be.
        let scale = max(0, min((size.width - 2 * margin) / width, (size.height - 2 * margin) / max(height, 8)))
        let origin = CGPoint(x: (size.width - width * scale) / 2, y: (size.height - height * scale) / 2)
        func point(_ p: ShapePoint) -> CGPoint { CGPoint(x: origin.x + p.x * scale, y: origin.y + p.y * scale) }
        func path(_ points: [ShapePoint]) -> Path {
            var path = Path()
            path.addLines(points.map(point))
            return path
        }
        let lineWidth = min(max(scale * 0.3, 2.5), 8)
        // Connectors first: where one lies on a letter stroke, the stroke covers it (nothing new is seen there).
        for connector in preview.connectors {
            context.stroke(path(connector), with: .color(AppTheme.previewInk),
                           style: StrokeStyle(lineWidth: max(1.5, lineWidth * 0.5), lineCap: .butt, dash: [6, 4]))
        }
        for stroke in preview.strokes {
            context.stroke(path(stroke), with: .color(AppTheme.drawingInk),
                           style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        }
        let radius = max(5, lineWidth)
        func box(_ center: CGPoint) -> CGRect {
            CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        }
        context.fill(Path(ellipseIn: box(point(preview.start))), with: .color(AppTheme.routeStart))
        let end = box(point(preview.end)).insetBy(dx: radius * 0.12, dy: radius * 0.12)
        context.fill(Path(end), with: .color(AppTheme.textPrimary))
    }
}
