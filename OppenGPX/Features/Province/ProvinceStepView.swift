import SwiftUI

/// Step 1: the Turkey overview map next to a searchable province list; both edit the same selection.
struct ProvinceStepView: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.small) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("province.title")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Text("province.subtitle")
                        .font(.callout)
                        .foregroundStyle(AppTheme.textSecondary)
                }
                if let map = model.map {
                    TurkeyMapView(data: map, selection: model.selection)
                    if !map.failedCodes.isEmpty {
                        Label("province.map.partial", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(AppTheme.warning)
                    }
                }
            }
            .padding(AppTheme.Spacing.medium)
            Divider()
            ProvinceListView(selection: model.selection) { model.next() }
                .frame(width: AppTheme.sidePanelWidth)
        }
    }
}
