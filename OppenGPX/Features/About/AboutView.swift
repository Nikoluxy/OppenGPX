import SwiftUI

/// About: app and data version, the OSM snapshot date, the code and data licences, and the full NOTICE, GPL-3.0 and ODbL 1.0 texts.
struct AboutView: View {
    let model: AppModel
    @State private var legal = LegalPick.notice
    private let texts = LegalTexts.bundled()

    enum LegalPick: Hashable { case notice, gpl, odbl }

    var body: some View {
        let info = model.aboutInfo()
        VStack(spacing: AppTheme.Spacing.medium) {
            VStack(spacing: 6) {
                AppMark().frame(width: 64, height: 64).scaleEffect(1.0)
                Text(verbatim: "ÖppenGPX")
                    .font(.title.weight(.bold))
                    .foregroundStyle(AppTheme.textPrimary)
                Text("about.tagline")
                    .font(.callout)
                    .foregroundStyle(AppTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .accessibilityElement(children: .combine)
            VStack(spacing: 6) {
                row("about.version", "\(info.appVersion) (\(info.build))")
                row("about.data", info.dataVersion)
                row("about.snapshot", info.osmSnapshot)
            }
            .padding(AppTheme.Spacing.small + 4)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
            VStack(spacing: 2) {
                Text("about.licence.code")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                Text("about.attribution")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
            }
            .multilineTextAlignment(.center)
            Text("about.offline")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .multilineTextAlignment(.center)
            Picker(selection: $legal) {
                Text("about.legal.notice").tag(LegalPick.notice)
                Text("about.legal.gpl").tag(LegalPick.gpl)
                Text("about.legal.odbl").tag(LegalPick.odbl)
            } label: {
                Text("about.legal.picker")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel(Text("about.legal.picker"))
            Group {
                if let texts {
                    ScrollView {
                        Text(verbatim: text(of: texts))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(AppTheme.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(AppTheme.Spacing.small)
                    }
                } else {
                    Text("about.legal.missing")
                        .foregroundStyle(AppTheme.warning)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: 220)
            .background(AppTheme.card, in: RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous).strokeBorder(AppTheme.border, lineWidth: 1)
            }
        }
        .padding(AppTheme.Spacing.large)
        .frame(width: 540)
        .background(AppTheme.background)
        .navigationTitle(Text("about.title"))   // the window title follows the in-app language
    }

    private func text(of texts: LegalTexts.Texts) -> String {
        switch legal {
        case .notice: texts.notice
        case .gpl: texts.gpl
        case .odbl: texts.odbl
        }
    }

    private func row(_ key: LocalizedStringKey, _ value: String?) -> some View {
        HStack {
            Text(key).foregroundStyle(AppTheme.textSecondary)
            Spacer()
            if let value {
                Text(verbatim: value).monospacedDigit().foregroundStyle(AppTheme.textPrimary).textSelection(.enabled)
            } else {
                Text("about.unknown").foregroundStyle(AppTheme.textSecondary)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}
