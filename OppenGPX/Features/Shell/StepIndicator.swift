import SwiftUI

/// "1 İl — 2 Çiz — 3 Sonuçlar": the current step has the accent colour, finished steps show a check mark and
/// can be clicked to go back; later steps are enabled only once their requirements are met.
struct StepIndicator: View {
    let current: WizardStep
    let canGo: (WizardStep) -> Bool
    let onSelect: (WizardStep) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(WizardStep.allCases, id: \.rawValue) { step in
                if step != .province {
                    Rectangle()
                        .fill(step.rawValue <= current.rawValue ? AppTheme.accent : AppTheme.border)
                        .frame(width: 40, height: 2)
                        .accessibilityHidden(true)
                }
                StepChip(step: step, current: current, enabled: canGo(step)) { onSelect(step) }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct StepChip: View {
    let step: WizardStep
    let current: WizardStep
    let enabled: Bool
    let action: () -> Void

    private var isCurrent: Bool { step == current }
    private var isDone: Bool { step.rawValue < current.rawValue }

    var body: some View {
        Button {
            if !isCurrent { action() }
        } label: {
            HStack(spacing: 8) {
                badge
                Text(titleKey)
                    .font(.system(size: 13, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? AppTheme.textPrimary : AppTheme.textSecondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled && !isCurrent)
        .opacity(enabled || isCurrent ? 1 : 0.55)
        .accessibilityLabel(Text(titleKey))
        .accessibilityValue(accessibilityValueText)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }

    private var badge: some View {
        ZStack {
            Circle()
                .fill(isCurrent ? AppTheme.accent : Color.clear)
            Circle()
                .strokeBorder(isCurrent || isDone ? AppTheme.accent : AppTheme.border, lineWidth: 1.5)
            if isDone {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(AppTheme.accentText)
            } else {
                Text(verbatim: "\(step.rawValue + 1)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isCurrent ? AppTheme.onAccent : AppTheme.textSecondary)
            }
        }
        .frame(width: 26, height: 26)
    }

    private var titleKey: LocalizedStringKey {
        switch step {
        case .province: "step.province"
        case .draw: "step.draw"
        case .results: "step.results"
        }
    }

    private var accessibilityValueText: Text {
        if isCurrent { return Text("step.a11y.current") }
        if isDone { return Text("step.a11y.done") }
        return enabled ? Text(verbatim: "") : Text("step.a11y.locked")
    }
}
