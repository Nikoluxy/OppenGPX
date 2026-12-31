import SwiftUI

/// The searchable province list. Search ignores case and diacritics ("istanbul" finds İstanbul);
/// Return in the search field selects the first match, Down moves into the list, Return in the list
/// continues to the next step.
struct ProvinceListView: View {
    @Bindable var selection: ProvinceSelectionModel
    let onConfirm: () -> Void
    @FocusState private var focus: Field?

    private enum Field { case search, list }

    var body: some View {
        VStack(spacing: 0) {
            searchField
                .padding(AppTheme.Spacing.small + 4)
            Divider()
            let items = selection.filtered
            if items.isEmpty {
                Text("province.list.empty")
                    .foregroundStyle(AppTheme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List(items, selection: Binding(get: { selection.selectedCode },
                                                   set: { selection.select($0) })) { province in
                        row(province)
                            .tag(province.code)
                            .listRowBackground(province.code == selection.hoveredCode
                                               && province.code != selection.selectedCode
                                               ? AppTheme.accentSoft : Color.clear)
                    }
                    .listStyle(.plain)
                    .focused($focus, equals: .list)
                    .onKeyPress(.return) {
                        guard selection.selected != nil else { return .ignored }
                        onConfirm()
                        return .handled
                    }
                    .onChange(of: selection.selectedCode) { _, code in
                        if let code { proxy.scrollTo(code) }
                    }
                    .onAppear {
                        // A remembered province far down the list must be visible at launch.
                        if let code = selection.selectedCode { proxy.scrollTo(code, anchor: .center) }
                    }
                    .accessibilityLabel(Text("province.list.a11y"))
                }
            }
        }
        .background(AppTheme.background)
        .tint(AppTheme.accent)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(AppTheme.textSecondary)
                .accessibilityHidden(true)
            TextField("province.search.prompt", text: $selection.query)
                .textFieldStyle(.plain)
                .accessibilityLabel(Text("province.search.prompt"))
                .focused($focus, equals: .search)
                .onSubmit { selection.selectFirstMatch() }
                .onKeyPress(.downArrow) {
                    focus = .list
                    return .handled
                }
            if !selection.query.isEmpty {
                Button {
                    selection.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(AppTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("province.search.clear"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous))
    }

    private func row(_ province: ProvinceItem) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: province.plateText)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .trailing)
            Text(verbatim: province.nameTr)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
