import SwiftUI

/// The results: status, up to five result cards and the detail panel on the left, the schematic map on the right.
/// Without any route the screen explains why and what to change.
struct ResultsView: View {
    let model: AppModel
    let results: MatchResults

    var body: some View {
        if results.items.isEmpty {
            NoRouteView(model: model, results: results)
        } else {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: AppTheme.Spacing.medium) {
                        StatusBanner(results: results)
                        if results.showsSparseBicycleWarning { BicycleWarning() }
                        if let note = results.rankingNoteKey {
                            // The order is not the score alone, so a card can score higher than the one above it.
                            Text(LocalizedStringKey(note))
                                .font(.caption)
                                .foregroundStyle(AppTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        VStack(spacing: AppTheme.Spacing.small) {
                            ForEach(results.items) { item in
                                ResultCard(item: item, isSelected: item.rank == model.browser.selectedRank) {
                                    model.browser.select(rank: item.rank)
                                }
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(Text("results.list.a11y"))
                    }
                    .padding(AppTheme.Spacing.medium)
                }
                Divider()
                ExportBar(model: model)
                }
                .frame(width: 330)
                .background(AppTheme.surface)
                Divider()
                VStack(spacing: AppTheme.Spacing.small) {
                    SchematicMapView(browser: model.browser)
                    if let item = model.browser.selectedItem { RouteDetailView(item: item, pace: model.settings.pace) }
                }
                .padding(AppTheme.Spacing.small)
            }
        }
    }
}

/// The pinned "GPX'e aktar…" button under the result cards (⌘E does the same from the Route menu).
struct ExportBar: View {
    let model: AppModel

    var body: some View {
        Button {
            model.export.present()
        } label: {
            Label("export.button", systemImage: "square.and.arrow.up")
                .frame(maxWidth: .infinity, minHeight: 24)
                .onAccentLabel()
        }
        .buttonStyle(.borderedProminent)
        .tint(AppTheme.accent)
        .controlSize(.large)
        .disabled(model.browser.selectedItem == nil)
        .accessibilityLabel(Text("export.button.a11y"))
        .padding(AppTheme.Spacing.medium)
    }
}

/// "3 rota bulundu", the no-route texts and "shape too large" with its numbers.
struct StatusBanner: View {
    let results: MatchResults

    var body: some View {
        let isFound: Bool = { if case .found = results.status { return true } else { return false } }()
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: isFound ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isFound ? AppTheme.bandVeryGood : AppTheme.warning)
                .accessibilityHidden(true)
            MessageText(message: results.statusMessage)
                .font(isFound ? .headline : .callout)
                .foregroundStyle(AppTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

struct BicycleWarning: View {
    var body: some View {
        Label {
            Text("results.bicycleWarning")
                .font(.callout)
                .foregroundStyle(AppTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "bicycle")
                .foregroundStyle(AppTheme.warning)
        }
        .padding(AppTheme.Spacing.small + 4)
        .background(AppTheme.warningSoft, in: RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous))
    }
}

/// Nothing suitable (or the shape does not fit): the reason, concrete suggestions and a way back to the drawing.
struct NoRouteView: View {
    let model: AppModel
    let results: MatchResults

    var body: some View {
        VStack(spacing: AppTheme.Spacing.medium) {
            StatusBanner(results: results)
                .frame(maxWidth: 460, alignment: .leading)
            if results.showsSparseBicycleWarning { BicycleWarning().frame(maxWidth: 460) }
            if results.showsSuggestions {
                VStack(alignment: .leading, spacing: 8) {
                    Text("results.suggestions.title")
                        .font(.headline)
                        .foregroundStyle(AppTheme.textPrimary)
                    ForEach(results.suggestions, id: \.key) { item in
                        suggestion(item.symbol, LocalizedStringKey(item.key))
                    }
                }
                .frame(maxWidth: 460, alignment: .leading)
            }
            Button {
                model.back()
            } label: {
                Label("results.back", systemImage: "chevron.left")
                    .onAccentLabel()
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            .controlSize(.large)
        }
        .padding(AppTheme.Spacing.large)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func suggestion(_ symbol: String, _ key: LocalizedStringKey) -> some View {
        Label {
            Text(key).foregroundStyle(AppTheme.textPrimary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(AppTheme.accentText)
        }
    }
}
