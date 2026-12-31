import SwiftUI

/// The wizard shell: header with the step indicator, the current step, and back/next navigation.
struct WizardView: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.undoManager) private var undoManager
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch model.step {
                case .province: ProvinceStepView(model: model)
                case .draw: DrawStepView(model: model)
                case .results: ResultsStepView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: model.step)
        .background(StepShortcuts(model: model))
        .sheet(isPresented: Bindable(model.export).isPresented) { ExportSheetView(model: model) }
        .onAppear { connectDrawing() }
        .onChange(of: undoManager) { connectDrawing() }
        .onChange(of: locale) { connectDrawing() }
    }

    /// The drawing registers its undo steps with the window's undo manager (Edit > Undo, Cmd+Z).
    private func connectDrawing() {
        model.drawing.attach(undoManager: undoManager)
        model.drawing.localizer = L10n(locale: locale)
        model.writing.attach(undoManager: undoManager)
        model.writing.localizer = L10n(locale: locale)
    }

    private var header: some View {
        HStack(spacing: AppTheme.Spacing.large) {
            HStack(spacing: 10) {
                AppMark().frame(width: 26, height: 26)
                Text(verbatim: "ÖppenGPX")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(AppTheme.textPrimary)
            }
            Spacer(minLength: 0)
            StepIndicator(current: model.step,
                          canGo: { model.canGo(to: $0) },
                          onSelect: { model.go(to: $0) })
            Spacer(minLength: 0)
            // Balances the logo so the indicator stays centred.
            Color.clear.frame(width: 140, height: 1)
        }
        .padding(.horizontal, AppTheme.Spacing.large)
        .padding(.vertical, 12)
        .background(AppTheme.background)
    }

    private var footer: some View {
        HStack {
            if model.step != .province {
                Button {
                    model.back()
                } label: {
                    Label("nav.back", systemImage: "chevron.left")
                }
                .controlSize(.large)
            }
            Spacer()
            if model.step == .province {
                Button {
                    model.next()
                } label: {
                    Label("nav.next", systemImage: "chevron.right")
                        .labelStyle(TrailingIconLabelStyle())
                        .onAccentLabel()
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .controlSize(.large)
                .disabled(!model.canAdvance)
            }
        }
        .padding(.horizontal, AppTheme.Spacing.large)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
        .background(AppTheme.surface)
    }
}

/// Title first, icon last (for "next" buttons).
struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.title
            configuration.icon
        }
    }
}

/// The logo mark in the accent colour: a rounded square with a looping route.
struct AppMark: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(AppTheme.accent)
            .overlay {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(AppTheme.onAccent)
            }
            .accessibilityHidden(true)
    }
}
