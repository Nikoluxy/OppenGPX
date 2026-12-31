import Foundation

/// A province ready for matching: the verified graph and the matcher's province (outline, safe mask
/// and distance-field caches live in `matchProvince`).
public struct LoadedProvince: Sendable {
    public let entry: ProvinceManifestEntry
    public let graph: RoutingGraph
    public let matchProvince: ShapeMatchProvince
}

/// Session cache of loaded provinces with a simple memory bound: the most recently used `capacity`
/// provinces stay, older ones are dropped (their memory-mapped packs are released once nothing else
/// holds them). Loading (mmap, SHA-256, outline decoding) runs on this actor, never on the main thread.
public actor ProvinceCache {
    public static let defaultCapacity = 3

    private let store: BundledProvincePackStore
    private let capacity: Int
    /// Least recently used first.
    private var entries: [LoadedProvince] = []
    public private(set) var loadCount = 0

    public init(directory: URL? = nil, capacity: Int = ProvinceCache.defaultCapacity) {
        store = BundledProvincePackStore(directory: directory)
        self.capacity = max(1, capacity)
    }

    /// Codes currently held, least recently used first.
    public var cachedCodes: [String] { entries.map(\.entry.code) }

    /// The province for `code`: from the cache, or loaded and verified now (throws on a missing,
    /// damaged or unverifiable pack).
    public func province(for code: String) throws -> LoadedProvince {
        if let index = entries.firstIndex(where: { $0.entry.code == code }) {
            let hit = entries.remove(at: index)
            entries.append(hit)
            return hit
        }
        guard let entry = try store.availableProvinces().first(where: { $0.code == code }) else {
            throw OGPXError.provinceNotFound(code)
        }
        let graph = try store.loadGraph(for: code)
        let loaded = LoadedProvince(entry: entry, graph: graph, matchProvince: ShapeMatchProvince(graph: graph))
        loadCount += 1
        entries.append(loaded)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        return loaded
    }

    /// The data file behind `code`, for error messages: the pack's file name, or the manifest's when the manifest cannot be
    /// read or does not list the province.
    public func packFileName(for code: String) -> String {
        (try? store.availableProvinces())?.first { $0.code == code }?.file ?? "provinces.json"
    }

    public func removeAll() {
        entries.removeAll()
    }
}
