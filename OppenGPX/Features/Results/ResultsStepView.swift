import SwiftUI

/// Step 3: the progress screen while the search runs, then the results (or the honest "nothing found" screens).
struct ResultsStepView: View {
    let model: AppModel

    var body: some View {
        switch model.run.state {
        case .idle:
            Color.clear
        case .loadingPack, .matching:
            MatchProgressView(model: model)
        case let .failed(problem):
            PackErrorView(problem: problem)
        case .finished:
            if let results = model.run.results {
                if let problem = results.packProblem {
                    PackErrorView(problem: problem)   // ShapeMatchStatus.invalidPack
                } else {
                    ResultsView(model: model, results: results)
                }
            }
        }
    }
}

/// Phase name, percent, elapsed time and Cancel. Loading the province pack (first search in a province) is part of it.
struct MatchProgressView: View {
    let model: AppModel

    var body: some View {
        let state = model.run.state
        VStack(spacing: AppTheme.Spacing.medium) {
            Text("progress.title")
                .font(.title2.weight(.semibold))
                .foregroundStyle(AppTheme.textPrimary)
            VStack(spacing: 10) {
                switch state {
                case let .matching(phase, fraction):
                    ProgressView(value: fraction)
                        .tint(AppTheme.accent)
                        .frame(width: 360)
                        // A widened search starts the bar again: a new bar, so the old one does not slide backwards.
                        .id(phase == .widening)
                    HStack(spacing: 8) {
                        Text(LocalizedStringKey(phase.catalogKey))
                            .foregroundStyle(AppTheme.textPrimary)
                        Text(fraction, format: .percent.precision(.fractionLength(0)))   // locale: "%35" in Turkish, "35%" in English
                            .monospacedDigit()
                            .foregroundStyle(AppTheme.accentText)
                            .fontWeight(.semibold)
                    }
                default:
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(AppTheme.accent)
                        .frame(width: 360)
                    Text(LocalizedStringKey(MatchRunPhase.loadingPack.catalogKey))
                        .foregroundStyle(AppTheme.textPrimary)
                }
            }
            .accessibilityElement(children: .combine)
            ElapsedTimeText(since: model.run.startedAt)
            Text("progress.hint")
                .font(.callout)
                .foregroundStyle(AppTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
            Button("progress.cancel") { model.cancelSearch() }
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
        }
        .padding(AppTheme.Spacing.large)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ElapsedTimeText: View {
    let since: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let seconds = max(0, since.map { context.date.timeIntervalSince($0) } ?? 0)
            HStack(spacing: 6) {
                Text("progress.elapsed")
                Text(verbatim: Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)))
                    .monospacedDigit()
            }
            .font(.callout)
            .foregroundStyle(AppTheme.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}
