import SwiftUI

/// The blocking "data pack damaged" screen: clear text, no crash, nothing to click. Used when the
/// manifest or the packs cannot be read, and for `ShapeMatchStatus.invalidPack`. The small diagnostic
/// line is the localized error kind and the file name; Debug builds add the raw error text (`DataProblem`).
struct PackErrorView: View {
    let problem: DataProblem
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: AppTheme.Spacing.medium) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44))
                .foregroundStyle(AppTheme.accent)
                .accessibilityHidden(true)
            Text("error.pack.title")
                .font(.title2.weight(.semibold))
                .foregroundStyle(AppTheme.textPrimary)
            Text("error.pack.body")
                .multilineTextAlignment(.center)
                .foregroundStyle(AppTheme.textSecondary)
                .frame(maxWidth: 420)
            Text(verbatim: "\(L10n(locale: locale).string("error.pack.detail")): \(diagnostic)")
                .font(.caption.monospaced())
                .foregroundStyle(AppTheme.textSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: 520)
                .padding(.top, 4)
        }
        .padding(AppTheme.Spacing.large)
        .accessibilityElement(children: .combine)
    }

    private var diagnostic: String {
        problem.diagnostic(L10n(locale: locale), includingDeveloperDetail: BuildFlavor.showsDeveloperDetail && !debugHidesDeveloperDetail())
    }
}
