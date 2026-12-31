import SwiftUI

extension QualityBand {
    var color: Color {
        switch self {
        case .veryGood: AppTheme.bandVeryGood
        case .good: AppTheme.bandGood
        case .rough: AppTheme.bandRough
        }
    }
}

/// One result: quality band as the main label, the score small, length, profile icon and a mini preview of the
/// route over the shape.
struct ResultCard: View {
    let item: RouteResultItem
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                RoutePreviewThumbnail(preview: item.preview, isSelected: isSelected)
                    .frame(width: 72, height: 72)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: L10n(locale: locale).string("results.card.rank", arguments: [.count(item.rank)]))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.textSecondary)
                    if let band = item.band {
                        Text(LocalizedStringKey(band.catalogKey))
                            .font(.headline)
                            .foregroundStyle(band.color)
                    }
                    HStack(spacing: 6) {
                        Image(systemName: item.activity.symbolName)
                            .accessibilityHidden(true)
                        Text(verbatim: SizeFormatting.kilometers(item.lengthKilometers, locale: locale))
                            .monospacedDigit()
                    }
                    .font(.callout)
                    .foregroundStyle(AppTheme.textPrimary)
                    Text(verbatim: L10n(locale: locale).string("quality.score", arguments: [.count(Int(item.score.rounded()))]))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(AppTheme.textSecondary)
                    if let flagged = flaggedText {
                        Label {
                            Text(verbatim: flagged)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.warning)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(AppTheme.Spacing.small)
            .background(isSelected ? AppTheme.accentSoft : AppTheme.card,
                        in: RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                    .strokeBorder(isSelected ? AppTheme.accent : AppTheme.border, lineWidth: isSelected ? 2 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityDescription))
        .accessibilityHint(Text("results.card.hint"))
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : [.isButton])
    }

    /// "Okunmayabilir: Ö, G" for a text result with flagged letters, else nil.
    private var flaggedText: String? {
        let letters = item.flaggedLetters
        guard !letters.isEmpty else { return nil }
        return L10n(locale: locale).string("results.card.unreadable",
                                           arguments: [.text(letters.map { String($0.character) }.joined(separator: ", "))])
    }

    /// "Rota 1, Çok iyi uyum, 5,2 km, Skor 82" for VoiceOver (the thumbnail is decorative).
    private var accessibilityDescription: String {
        let l10n = L10n(locale: locale)
        var parts = [l10n.string("results.card.rank", arguments: [.count(item.rank)])]
        if let band = item.band { parts.append(l10n.string(band.catalogKey)) }
        parts.append(SizeFormatting.kilometers(item.lengthKilometers, locale: locale))
        parts.append(l10n.string("quality.score", arguments: [.count(Int(item.score.rounded()))]))
        if let flaggedText { parts.append(flaggedText) }
        return parts.joined(separator: ", ")
    }
}

/// The route (accent colour when its card is selected, else grey) over the placed shape (dashed), fitted to the thumbnail.
struct RoutePreviewThumbnail: View {
    let preview: RoutePreview
    let isSelected: Bool

    var body: some View {
        Canvas { context, size in
            guard !preview.bounds.isNull else { return }
            let viewport = MapViewport(bounds: preview.bounds, size: size, padding: 8)
            func path(_ points: [CGPoint]) -> Path {
                var path = Path()
                path.addLines(points.map(viewport.viewPoint(fromMap:)))
                return path
            }
            context.stroke(path(preview.shape), with: .color(AppTheme.previewInk),
                           style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round, dash: [3, 3]))
            context.stroke(path(preview.route), with: .color(isSelected ? AppTheme.routeInk : AppTheme.routeInkUnselected),
                           style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
        }
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous))
        .accessibilityHidden(true)
    }
}
