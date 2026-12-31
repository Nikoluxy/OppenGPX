import Foundation

/// One province as the UI sees it (a manifest entry plus a precomputed search key).
public struct ProvinceItem: Identifiable, Hashable, Sendable {
    public let code: String
    public let plate: Int
    public let nameTr: String
    public let nameEn: String
    /// Folded Turkish and English names, used by `ProvinceCatalog.search`.
    let foldedNames: [String]

    public var id: String { code }
    /// Two-digit plate code, "01" ... "81".
    public var plateText: String { String(format: "%02d", plate) }

    public init(entry: ProvinceManifestEntry) {
        code = entry.code
        plate = entry.plate
        nameTr = entry.nameTr
        nameEn = entry.nameEn
        foldedNames = [TextFolding.fold(entry.nameTr), TextFolding.fold(entry.nameEn)]
    }
}

/// The 81 provinces, ordered by plate code, with diacritic- and case-insensitive search.
public struct ProvinceCatalog: Sendable, Equatable {
    public let provinces: [ProvinceItem]
    private let indexByCode: [String: Int]

    public static let empty = ProvinceCatalog(entries: [])

    public init(entries: [ProvinceManifestEntry]) {
        provinces = entries.sorted { $0.plate < $1.plate }.map(ProvinceItem.init(entry:))
        indexByCode = Dictionary(uniqueKeysWithValues: provinces.enumerated().map { ($1.code, $0) })
    }

    public func province(code: String) -> ProvinceItem? {
        indexByCode[code].map { provinces[$0] }
    }

    /// Provinces matching `query`: every whitespace-separated word of the query must be contained in a
    /// folded name, or be the start of the plate code (with or without the leading zero). Names that
    /// start with the query (and an exact plate match) come first; the rest follow in plate order.
    /// An empty query returns every province.
    public func search(_ query: String) -> [ProvinceItem] {
        let words = TextFolding.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return provinces }
        let matches = provinces.filter { province in
            words.allSatisfy { word in
                province.foldedNames.contains { $0.contains(word) } || Self.plateMatches(province, word)
            }
        }
        let first = words[0]
        func isPrefixMatch(_ province: ProvinceItem) -> Bool {
            province.foldedNames.contains { $0.hasPrefix(first) }
                || (first.allSatisfy(\.isNumber) && (Int(first) == province.plate))
        }
        return matches.filter(isPrefixMatch) + matches.filter { !isPrefixMatch($0) }
    }

    private static func plateMatches(_ province: ProvinceItem, _ word: String) -> Bool {
        guard word.allSatisfy(\.isNumber) else { return false }
        return province.plateText.hasPrefix(word) || String(province.plate).hasPrefix(word)
    }
}
