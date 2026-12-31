import Foundation
import Observation

/// Province selection shared by the map and the list: the selected and the hovered province, the
/// search text, and the remembered last selection (UserDefaults, a per-user convenience only).
@MainActor
@Observable
public final class ProvinceSelectionModel {
    public static let lastProvinceKey = "ogpx.lastProvinceCode"

    public private(set) var catalog: ProvinceCatalog
    public private(set) var selectedCode: String?
    public var hoveredCode: String?
    public var query = ""

    @ObservationIgnored private let defaults: UserDefaults

    public init(catalog: ProvinceCatalog = .empty, defaults: UserDefaults = .standard) {
        self.catalog = catalog
        self.defaults = defaults
        restoreLastSelection()
    }

    /// Installs the catalog (after the data has loaded) and restores the remembered province.
    public func setCatalog(_ catalog: ProvinceCatalog) {
        self.catalog = catalog
        if let selectedCode, catalog.province(code: selectedCode) == nil { self.selectedCode = nil }
        if selectedCode == nil { restoreLastSelection() }
    }

    public var selected: ProvinceItem? { selectedCode.flatMap { catalog.province(code: $0) } }
    public var hovered: ProvinceItem? { hoveredCode.flatMap { catalog.province(code: $0) } }
    public var filtered: [ProvinceItem] { catalog.search(query) }

    /// Selects a province (`nil` clears the selection). Unknown codes are ignored.
    public func select(_ code: String?) {
        guard let code else {
            selectedCode = nil
            return
        }
        guard catalog.province(code: code) != nil, code != selectedCode else { return }
        selectedCode = code
        defaults.set(code, forKey: Self.lastProvinceKey)
    }

    /// Return in the search field: selects the first match.
    public func selectFirstMatch() {
        if let first = filtered.first { select(first.code) }
    }

    private func restoreLastSelection() {
        if let code = defaults.string(forKey: Self.lastProvinceKey), catalog.province(code: code) != nil {
            selectedCode = code
        }
    }
}
