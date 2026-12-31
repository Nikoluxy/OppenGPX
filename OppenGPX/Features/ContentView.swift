import SwiftUI

/// The window content: a loading state, the blocking data-pack error screen, or the 3-step wizard.
struct ContentView: View {
    let model: AppModel

    var body: some View {
        Group {
            switch model.loadState {
            case .loading:
                VStack(spacing: AppTheme.Spacing.medium) {
                    ProgressView()
                    Text("loading.data")
                        .foregroundStyle(AppTheme.textSecondary)
                }
            case let .failed(problem):
                PackErrorView(problem: problem)
            case .ready:
                WizardView(model: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.background)
        .frame(minWidth: AppTheme.minimumWindowSize.width, minHeight: AppTheme.minimumWindowSize.height)
        .task { await model.loadData() }
    }
}
