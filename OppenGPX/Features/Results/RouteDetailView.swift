import SwiftUI

/// Score components of the selected result, its total length and the estimated time per activity.
struct RouteDetailView: View {
    let item: RouteResultItem
    let pace: ActivityPace
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.small + 2) {
            metrics
            if !item.letters.isEmpty {
                Divider()
                LetterLegibilityRow(letters: item.letters)
            }
        }
        .fixedSize(horizontal: false, vertical: true)   // the dividers would otherwise stretch the card to the full height
        .padding(AppTheme.Spacing.medium - 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                .strokeBorder(AppTheme.border, lineWidth: 1)
        }
    }

    private var metrics: some View {
        let l10n = L10n(locale: locale)
        let components = item.components
        return HStack(alignment: .top, spacing: AppTheme.Spacing.large) {
            VStack(alignment: .leading, spacing: 6) {
                Text("detail.title")
                    .font(.headline)
                    .foregroundStyle(AppTheme.textPrimary)
                row("ruler", Text("detail.length"), Text(verbatim: SizeFormatting.kilometers(item.lengthKilometers, locale: locale)))
                if let requested = item.requestedKm {
                    row("target", Text("detail.requested"), Text(verbatim: SizeFormatting.kilometers(requested, locale: locale)))
                }
                line("scope", l10n.string("detail.meanDeviation", arguments: [.count(Int(components.meanDeviationMeters.rounded()))]))
                line("arrow.up.and.down.and.arrow.left.and.right",
                     l10n.string("detail.hausdorff", arguments: [.count(Int(components.hausdorffMeters.rounded()))]))
                line("arrow.triangle.branch", l10n.string("detail.spurs", arguments: [.count(components.spurCount)]))
                line("arrow.uturn.left", l10n.string("detail.uturns", arguments: [.count(components.uTurnCount)]))
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("detail.durations")
                    .font(.headline)
                    .foregroundStyle(AppTheme.textPrimary)
                ForEach(RoutingActivity.allCases, id: \.self) { activity in
                    HStack(spacing: 8) {
                        Image(systemName: activity.symbolName)
                            .frame(width: 20)
                            .foregroundStyle(AppTheme.accentText)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(activity.titleKey)
                                .foregroundStyle(AppTheme.textPrimary)
                            Text(verbatim: paceText(activity, l10n))
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        Spacer(minLength: 12)
                        Text(verbatim: l10n.string(DurationFormatting.message(seconds: item.duration(for: activity, pace: pace))))
                            .monospacedDigit()
                            .fontWeight(.semibold)
                            .foregroundStyle(AppTheme.textPrimary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(width: 210)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// "6:00 /km", "12:00 /km" or "20 km/h" from the pace in the settings.
    private func paceText(_ activity: RoutingActivity, _ l10n: L10n) -> String {
        switch activity {
        case .running: "\(PaceFormatting.minutesSeconds(pace.runningSecondsPerKilometer)) /km"
        case .walking: "\(PaceFormatting.minutesSeconds(pace.walkingSecondsPerKilometer)) /km"
        case .cycling: l10n.string("pace.kmh", arguments: [.speed(pace.cyclingKilometersPerHour)])
        }
    }

    private func row(_ symbol: String, _ title: Text, _ value: Text) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(AppTheme.accentText).accessibilityHidden(true)
            title.foregroundStyle(AppTheme.textPrimary)
            Spacer()
            value.monospacedDigit().fontWeight(.semibold).foregroundStyle(AppTheme.textPrimary)
        }
        .accessibilityElement(children: .combine)
    }

    private func line(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(AppTheme.accentText).accessibilityHidden(true)
            Text(verbatim: text).foregroundStyle(AppTheme.textPrimary)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

/// Text results: one chip per letter; a warning where the route strays so far from the letter that it may not be
/// readable. A letter without a warning is not promised to be readable, and the note under the chips says so.
struct LetterLegibilityRow: View {
    let letters: [LetterLegibility]
    @Environment(\.locale) private var locale

    var body: some View {
        let l10n = L10n(locale: locale)
        VStack(alignment: .leading, spacing: 6) {
            Text("detail.legibility")
                .font(.headline)
                .foregroundStyle(AppTheme.textPrimary)
            HStack(spacing: 6) {
                ForEach(letters, id: \.glyphIndex) { letter in
                    chip(letter, l10n)
                }
                Spacer(minLength: 0)
            }
            Text("detail.legibility.note")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chip(_ letter: LetterLegibility, _ l10n: L10n) -> some View {
        let name = String(letter.character)
        let flagged = letter.exceedsLimits
        let verdict = l10n.string(flagged ? "detail.letter.unreadable" : "detail.letter.close", arguments: [.text(name)])
        let values = l10n.string("detail.letter.values", arguments: [.percent(letter.meanDeviationRatio),
                                                                    .percent(letter.hausdorffRatio)])
        return VStack(spacing: 2) {
            Text(verbatim: name)
                .font(.headline)
                .foregroundStyle(AppTheme.textPrimary)
            Image(systemName: flagged ? "exclamationmark.triangle.fill" : "minus")
                .font(.caption2.weight(.bold))
                .foregroundStyle(flagged ? AppTheme.warning : AppTheme.textSecondary)
        }
        .frame(width: 28, height: 38)
        .background(flagged ? AppTheme.warningSoft : AppTheme.surface,
                    in: RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous)
                .strokeBorder(flagged ? AppTheme.warning : AppTheme.border, lineWidth: 1)
        }
        .help(Text(verbatim: verdict + "\n" + values))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: verdict + ", " + values))
    }
}
