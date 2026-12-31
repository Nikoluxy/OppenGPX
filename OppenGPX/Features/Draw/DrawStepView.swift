import SwiftUI

/// Step 2: Draw (the drawing board with templates and edit tools) or Write (a typed text), plus the side panel
/// with the search parameters and the "Find routes" button.
struct DrawStepView: View {
    let model: AppModel
    @State private var confirmsClear = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: AppTheme.Spacing.small + 4) {
                modePicker
                switch model.inputMode {
                case .draw:
                    toolbar
                    GeometryReader { proxy in
                        let side = max(0, min(proxy.size.width, proxy.size.height))
                        DrawingBoardView(drawing: model.drawing)
                            .frame(width: side, height: side)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                    validationLine
                case .write:
                    WriteBoardView(writing: model.writing)
                }
            }
            .padding(AppTheme.Spacing.medium)
            Divider()
            DrawSidePanel(model: model)
                .frame(width: AppTheme.sidePanelWidth)
        }
        .confirmationDialog(Text("draw.clear.confirm.title"), isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("draw.clear", role: .destructive) { model.drawing.clear() }
            Button("draw.cancel", role: .cancel) {}
        } message: {
            Text("draw.clear.confirm.message")
        }
    }

    /// "Çiz / Yaz": each mode keeps its own content.
    private var modePicker: some View {
        Picker("mode.picker.a11y", selection: Bindable(model).inputMode) {
            ForEach(InputMode.allCases, id: \.self) { mode in
                Text(LocalizedStringKey(mode.catalogKey)).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(Text("mode.picker.a11y"))
    }

    private var toolbar: some View {
        HStack(alignment: .bottom, spacing: AppTheme.Spacing.medium) {
            TemplatePicker(drawing: model.drawing)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                toolButton("draw.undo", symbol: "arrow.uturn.backward", enabled: model.drawing.canUndo) {
                    model.drawing.undo()
                }
                toolButton("draw.redo", symbol: "arrow.uturn.forward", enabled: model.drawing.canRedo) {
                    model.drawing.redo()
                }
                toolButton("draw.clear", symbol: "trash", enabled: model.drawing.hasContent) {
                    confirmsClear = true
                }
                Toggle(isOn: Bindable(model.drawing).showsPreview) {
                    Label("draw.preview.toggle", systemImage: "eye")
                        .onAccentLabel(isFilled: model.drawing.showsPreview)
                }
                .toggleStyle(.button)
                .help(Text("draw.preview.help"))
                .disabled(model.drawing.normalizedShape == nil)
            }
        }
    }

    private func toolButton(_ title: LocalizedStringKey, symbol: String, enabled: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 22, height: 22)
        }
        .disabled(!enabled)
        .help(Text(title))
        .accessibilityLabel(Text(title))
    }

    /// The normalizer's complaint about a non-empty drawing, in Turkish or English; reserved height
    /// so the board does not jump when it appears.
    private var validationLine: some View {
        Group {
            if let error = model.drawing.validationError {
                Label {
                    MessageText(message: UIMessages.message(for: error))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(AppTheme.warning)
            } else {
                Color.clear.frame(height: 1)   // a bare Color would expand and halve the board
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
    }
}

/// Renders a `UIMessage` in the UI language. Messages without arguments use `Text(LocalizedStringKey)`;
/// messages with values are built through `L10n` for the environment locale.
struct MessageText: View {
    let message: UIMessage
    @Environment(\.locale) private var locale

    var body: some View {
        if message.arguments.isEmpty {
            Text(LocalizedStringKey(message.key))
        } else {
            Text(verbatim: L10n(locale: locale).string(message))
        }
    }
}
