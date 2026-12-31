import AppKit
import SwiftUI

/// The GPX export sheet: what the file is (a route, no timestamps), the file name and the save panel (`.fileExporter`).
/// After saving it offers "Finder'da göster" and a short help text.
struct ExportSheetView: View {
    let model: AppModel
    private let export: GPXExportModel
    @Environment(\.locale) private var locale
    @State private var pendingFile = GPXFile.empty
    @State private var showsSaver = false
    @State private var buildFailed = false

    init(model: AppModel) {
        self.model = model
        export = model.export
    }

    var body: some View {
        let l10n = L10n(locale: locale)
        VStack(alignment: .leading, spacing: AppTheme.Spacing.medium) {
            header(l10n)
            if let url = export.lastSavedURL {
                savedView(url)
            } else {
                formView(l10n)
            }
        }
        .padding(AppTheme.Spacing.large)
        .frame(width: 500)
        .background(AppTheme.background)
        .debugProbeExport { save() }
        .fileExporter(isPresented: $showsSaver, document: GPXDocument(file: pendingFile), contentType: .gpx,
                      defaultFilename: pendingFile.baseName) { result in
            switch result {
            case let .success(url): export.didSave(to: url)
            case let .failure(error):
                // Closing the panel with Cancel is not an error.
                if (error as? CocoaError)?.code != .userCancelled { export.didFail(error) }
            }
        }
    }

    private var item: RouteResultItem? { model.browser.selectedItem }
    private var request: MatchRequest? { model.run.results?.request }

    // MARK: Pieces

    private func header(_ l10n: L10n) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("export.title")
                .font(.title2.weight(.semibold))
                .foregroundStyle(AppTheme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            if let item, let request {
                Text(verbatim: "\(request.provinceName) · " + l10n.string("export.routeInfo", arguments: [.count(item.rank), .kilometers(item.lengthKilometers)]))
                    .font(.callout)
                    .foregroundStyle(AppTheme.textSecondary)
            }
        }
    }

    @ViewBuilder
    private func formView(_ l10n: L10n) -> some View {
        Text("export.route.help")
            .font(.callout)
            .foregroundStyle(AppTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

        if let request {
            let file = export.fileName(request: request)
            VStack(alignment: .leading, spacing: 2) {
                Text("export.filename")
                    .font(.caption)
                    .foregroundStyle(AppTheme.textSecondary)
                Text(verbatim: file)
                    .font(.callout.monospaced())
                    .foregroundStyle(AppTheme.textPrimary)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
        }

        if buildFailed || export.lastFailureReason != nil {
            VStack(alignment: .leading, spacing: 2) {
                Label {
                    Text(buildFailed ? "export.error.build" : "export.error.title")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(AppTheme.warning)
                if !buildFailed, let reason = export.lastFailureReason {
                    Text(verbatim: l10n.string(reason.catalogKey))
                        .font(.callout)
                        .foregroundStyle(AppTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // The system's message can name folders: Debug builds only.
                if let detail = export.lastErrorDetail, BuildFlavor.showsDeveloperDetail, !debugHidesDeveloperDetail() {
                    Text(verbatim: detail).font(.caption).foregroundStyle(AppTheme.textSecondary).textSelection(.enabled)
                }
            }
        }

        HStack {
            Spacer()
            Button("export.close") { export.dismiss() }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
            Button {
                save()
            } label: {
                Text("export.save").frame(minWidth: 80).onAccentLabel()
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder
    private func savedView(_ url: URL) -> some View {
        Label {
            Text("export.saved.title").font(.headline).foregroundStyle(AppTheme.textPrimary)
        } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(AppTheme.bandVeryGood)
        }
        Text(verbatim: url.lastPathComponent)
            .font(.callout.monospaced())
            .foregroundStyle(AppTheme.textSecondary)
            .textSelection(.enabled)
        VStack(alignment: .leading, spacing: 6) {
            Text("export.help.title")
                .font(.headline)
                .foregroundStyle(AppTheme.textPrimary)
            helpLine("export.help.strava", symbol: "figure.run")
            helpLine("export.help.garmin", symbol: "applewatch")
            helpLine("export.help.komoot", symbol: "map")
            Text("export.help.note")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
        }
        .accessibilityElement(children: .contain)
        HStack {
            Button("export.saved.another") { export.startAnother() }
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Label("export.saved.reveal", systemImage: "folder")
            }
            Button { export.dismiss() } label: { Text("export.close").onAccentLabel() }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.large)
    }

    private func helpLine(_ key: LocalizedStringKey, symbol: String) -> some View {
        Label {
            Text(key).foregroundStyle(AppTheme.textPrimary).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(AppTheme.accentText).accessibilityHidden(true)
        }
        .font(.callout)
    }

    // MARK: Actions

    private func save() {
        guard let item, let request else { return }
        do {
            pendingFile = try export.makeFile(item: item, request: request)
            buildFailed = false
            showsSaver = true
        } catch {
            buildFailed = true
        }
    }
}
