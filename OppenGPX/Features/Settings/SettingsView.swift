import SwiftUI

/// The Settings window (⌘,): language, defaults (activity, size) and the paces behind the time estimates.
struct SettingsView: View {
    @Bindable var settings: AppSettings
    @Environment(\.locale) private var locale

    var body: some View {
        let l10n = L10n(locale: locale)
        Form {
            Section {
                Picker(selection: $settings.language) {
                    ForEach(AppLanguage.allCases, id: \.self) { language in
                        Text(LocalizedStringKey(language.catalogKey)).tag(language)
                    }
                } label: {
                    Text("settings.language")
                }
                Text("settings.language.note")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            }
            Section {
                Picker(selection: $settings.defaultActivity) {
                    ForEach(RoutingActivity.allCases, id: \.self) { activity in
                        activityLabel(activity).tag(activity)
                    }
                } label: {
                    Text("settings.activity")
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("settings.size")
                        Spacer()
                        Text(verbatim: SizeFormatting.kilometers(settings.defaultSizeKm, locale: locale))
                            .monospacedDigit()
                            .foregroundStyle(AppTheme.accentText)
                    }
                    Slider(value: $settings.defaultSizeKm, in: AppModel.sizeRangeKm) {
                        Text("settings.size.a11y")
                    }
                    .labelsHidden()
                    .tint(AppTheme.accent)
                    .accessibilityLabel(Text("settings.size.a11y"))
                    .accessibilityValue(Text(verbatim: SizeFormatting.kilometers(settings.defaultSizeKm, locale: locale)))
                }
            } header: {
                Text("settings.defaults.title")
            }
            Section {
                paceRow(.running, value: $settings.runningSecondsPerKilometer, a11y: "settings.pace.a11y.running",
                        text: "\(PaceFormatting.minutesSeconds(settings.runningSecondsPerKilometer)) /km")
                paceRow(.walking, value: $settings.walkingSecondsPerKilometer, a11y: "settings.pace.a11y.walking",
                        text: "\(PaceFormatting.minutesSeconds(settings.walkingSecondsPerKilometer)) /km")
                speedRow(l10n)
                Text("settings.paces.note")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
            } header: {
                Text("settings.paces.title")
            }
            Section {
                Button("settings.reset") { settings.resetToDefaults() }
            }
        }
        .formStyle(.grouped)
        .tint(AppTheme.accent)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle(Text("settings.title"))
    }

    private func paceRow(_ activity: RoutingActivity, value: Binding<Double>, a11y: LocalizedStringKey, text: String) -> some View {
        LabeledContent {
            ValueStepper(label: a11y, valueText: text,
                         canDecrement: value.wrappedValue > AppSettings.runWalkSecondsPerKmRange.lowerBound,
                         canIncrement: value.wrappedValue < AppSettings.runWalkSecondsPerKmRange.upperBound) { direction in
                value.wrappedValue += Double(direction) * AppSettings.paceStepSeconds
            }
        } label: {
            activityLabel(activity)
        }
    }

    private func speedRow(_ l10n: L10n) -> some View {
        let text = l10n.string("pace.kmh", arguments: [.speed(settings.cyclingKilometersPerHour)])
        return LabeledContent {
            ValueStepper(label: "settings.pace.a11y.cycling", valueText: text,
                         canDecrement: settings.cyclingKilometersPerHour > AppSettings.rideKmhRange.lowerBound,
                         canIncrement: settings.cyclingKilometersPerHour < AppSettings.rideKmhRange.upperBound) { direction in
                settings.cyclingKilometersPerHour += Double(direction) * AppSettings.rideStepKmh
            }
        } label: {
            activityLabel(.cycling)
        }
    }

    /// Icon in a fixed-width column so the three rows line up.
    private func activityLabel(_ activity: RoutingActivity) -> some View {
        Label {
            Text(activity.titleKey)
        } icon: {
            Image(systemName: activity.symbolName).frame(width: 22)
        }
    }
}

/// A value with minus and plus buttons that VoiceOver treats as one adjustable element (label, value, swipe up/down). The system
/// `Stepper` with a hidden label exposes no label and a wrong value (0) to the accessibility tree, so the control is built here.
struct ValueStepper: View {
    let label: LocalizedStringKey
    let valueText: String
    let canDecrement: Bool
    let canIncrement: Bool
    /// -1 or +1.
    let onStep: (Int) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: valueText).monospacedDigit().foregroundStyle(AppTheme.textPrimary)
            HStack(spacing: 0) {
                Button { onStep(-1) } label: { Image(systemName: "minus").frame(width: 18, height: 18) }
                    .disabled(!canDecrement)
                    .accessibilityLabel(Text("settings.stepper.decrease"))
                Button { onStep(1) } label: { Image(systemName: "plus").frame(width: 18, height: 18) }
                    .disabled(!canIncrement)
                    .accessibilityLabel(Text("settings.stepper.increase"))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: valueText))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: if canIncrement { onStep(1) }
            case .decrement: if canDecrement { onStep(-1) }
            @unknown default: break
            }
        }
    }
}
