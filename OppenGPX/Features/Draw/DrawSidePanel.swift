import SwiftUI

extension RoutingActivity {
    var titleKey: LocalizedStringKey {
        switch self {
        case .running: "activity.running"
        case .walking: "activity.walking"
        case .cycling: "activity.cycling"
        }
    }

    var symbolName: String {
        switch self {
        case .running: "figure.run"
        case .walking: "figure.walk"
        case .cycling: "bicycle"
        }
    }
}

/// Activity, route length, the search scope and the "Find routes" button.
struct DrawSidePanel: View {
    @Bindable var model: AppModel
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.large) {
            activitySection
            switch model.inputMode {
            case .draw: sizeSection
            case .write: TextSizeSection(writing: model.writing, activity: model.activity)
            }
            scopeCard
            Spacer(minLength: 0)
            Button {
                model.findRoutes()
            } label: {
                Text("panel.find")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .onAccentLabel()
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canFindRoutes)
            .help(model.canFindRoutes ? Text(verbatim: "")
                  : Text(model.inputMode == .write ? "write.find.help" : "panel.find.help"))
        }
        .padding(AppTheme.Spacing.medium + 4)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(AppTheme.surface)
    }

    private var activitySection: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
            Text("panel.activity")
                .font(.headline)
                .foregroundStyle(AppTheme.textPrimary)
            HStack(spacing: 8) {
                ForEach(RoutingActivity.allCases, id: \.self) { activity in
                    ActivityButton(activity: activity, isSelected: model.activity == activity) {
                        model.activity = activity
                    }
                }
            }
        }
    }

    private var sizeSection: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
            HStack(alignment: .firstTextBaseline) {
                Text("panel.size")
                    .font(.headline)
                    .foregroundStyle(AppTheme.textPrimary)
                Spacer()
                Text(verbatim: SizeFormatting.kilometers(model.sizeKm, locale: locale))
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(AppTheme.accentText)
            }
            // Continuous slider; the model snaps the value to 0.5 km steps (a stepped slider would draw 59 tick marks).
            Slider(value: $model.sizeKm, in: AppModel.sizeRangeKm) {
                Text("panel.size.a11y")
            }
            .labelsHidden()
            .tint(AppTheme.accent)
            .accessibilityLabel(Text("panel.size.a11y"))
            .accessibilityValue(Text(verbatim: SizeFormatting.kilometers(model.sizeKm, locale: locale)))
            HStack {
                Text(verbatim: "1 km")
                Spacer()
                Text(verbatim: "30 km")
            }
            .font(.caption)
            .foregroundStyle(AppTheme.textSecondary)
            .accessibilityHidden(true)
            Text("panel.size.hint")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var scopeCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "scope")
                .font(.title3)
                .foregroundStyle(AppTheme.accentText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("panel.scope.title")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                if let province = model.selection.selected {
                    Text(verbatim: province.nameTr)
                        .font(.headline)
                        .foregroundStyle(AppTheme.textPrimary)
                } else {
                    Text("panel.scope.none")
                        .font(.callout)
                        .foregroundStyle(AppTheme.warning)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(AppTheme.Spacing.small + 4)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                .strokeBorder(AppTheme.border, lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Write mode: the route length (default: 500 m letters), the letter height it gives and the length the route
/// is expected to have.
private struct TextSizeSection: View {
    let writing: TextModel
    let activity: RoutingActivity
    @Environment(\.locale) private var locale

    var body: some View {
        let l10n = L10n(locale: locale)
        let size = writing.size
        let range = writing.routeKmRange
        let shown = size.map { SizeFormatting.kilometers($0.totalKm, locale: locale) } ?? "–"
        VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
            HStack(alignment: .firstTextBaseline) {
                Text("panel.size")
                    .font(.headline)
                    .foregroundStyle(AppTheme.textPrimary)
                Spacer()
                Text(verbatim: shown)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(AppTheme.accentText)
            }
            Slider(value: Binding(get: { clamp(size?.totalKm ?? 1, to: range ?? 1...30) },
                                  set: { writing.setRouteKm($0) }),
                   in: range ?? 1...30) {
                Text("panel.size.a11y")
            }
            .labelsHidden()
            .tint(AppTheme.accent)
            .disabled(range == nil)
            .accessibilityLabel(Text("panel.size.a11y"))
            .accessibilityValue(Text(verbatim: shown))
            if let range {
                HStack {
                    Text(verbatim: SizeFormatting.kilometers(range.lowerBound, locale: locale))
                    Spacer()
                    Text(verbatim: SizeFormatting.kilometers(range.upperBound, locale: locale))
                }
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .accessibilityHidden(true)
            }
            if let size {
                Text(verbatim: l10n.string("write.letterHeight", arguments: [.count(Int(size.letterHeightMeters.rounded()))]))
                    .font(.callout)
                    .foregroundStyle(AppTheme.textPrimary)
                Text(verbatim: l10n.string("write.estimate", arguments: [
                    .kilometers(TextRouteEstimate.routedKm(requestedKm: size.totalKm, profile: activity.profile.kind))]))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                Text(verbatim: l10n.string("write.estimate.hint",
                                           arguments: [.ratio(TextRouteEstimate.factor(for: activity.profile.kind))]))
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("write.useDefault") { writing.useDefaultSize() }
                .controlSize(.small)
                .disabled(writing.usesDefaultSize || size == nil)
        }
    }

    private func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

private struct ActivityButton: View {
    let activity: RoutingActivity
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: activity.symbolName)
                    .font(.system(size: 20))
                Text(activity.titleKey)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(isSelected ? AppTheme.onAccent : AppTheme.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(isSelected ? AppTheme.accent : AppTheme.card,
                        in: RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous)
                    .strokeBorder(isSelected ? Color.clear : AppTheme.border, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(activity.titleKey))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
