import CryptoKit
import Foundation

/// Per-component summary stored in `provinces.json`.
public struct ProvinceComponentSummary: Codable, Equatable, Sendable {
    public let id: Int
    public let nodes: Int
    public let edges: Int
    public let lengthKm: Double

    public init(id: Int, nodes: Int, edges: Int, lengthKm: Double) {
        self.id = id
        self.nodes = nodes
        self.edges = edges
        self.lengthKm = lengthKm
    }
}

/// One province record from `provinces.json`.
public struct ProvinceManifestEntry: Codable, Equatable, Sendable {
    public let code: String
    public let plate: Int
    public let nameTr: String
    public let nameEn: String
    public let file: String
    public let bytes: Int
    public let sha256: String
    /// [minLon, minLat, maxLon, maxLat]
    public let bbox: [Double]
    public let dataVersion: String
    public let nodeCount: Int?
    public let edgeCount: Int?
    public let componentCount: Int?
    public let largestComponentId: Int?
    public let components: [ProvinceComponentSummary]?

    public init(
        code: String,
        plate: Int,
        nameTr: String,
        nameEn: String,
        file: String,
        bytes: Int,
        sha256: String,
        bbox: [Double],
        dataVersion: String,
        nodeCount: Int? = nil,
        edgeCount: Int? = nil,
        componentCount: Int? = nil,
        largestComponentId: Int? = nil,
        components: [ProvinceComponentSummary]? = nil
    ) {
        self.code = code
        self.plate = plate
        self.nameTr = nameTr
        self.nameEn = nameEn
        self.file = file
        self.bytes = bytes
        self.sha256 = sha256
        self.bbox = bbox
        self.dataVersion = dataVersion
        self.nodeCount = nodeCount
        self.edgeCount = edgeCount
        self.componentCount = componentCount
        self.largestComponentId = largestComponentId
        self.components = components
    }
}

/// The top-level `provinces.json` manifest.
public struct ProvinceManifest: Codable, Equatable, Sendable {
    public let dataVersion: String
    public let formatVersion: Int
    public let provinces: [ProvinceManifestEntry]

    public init(dataVersion: String, formatVersion: Int, provinces: [ProvinceManifestEntry]) {
        self.dataVersion = dataVersion
        self.formatVersion = formatVersion
        self.provinces = provinces
    }
}

/// Access to province packs.
public protocol ProvincePackStore {
    func availableProvinces() throws -> [ProvinceManifestEntry]
    func loadGraph(for code: String) throws -> RoutingGraph
}

/// Loads province packs that ship inside the app bundle.
public final class BundledProvincePackStore: ProvincePackStore {
    public let directory: URL
    private let fileManager: FileManager
    private var cachedManifest: ProvinceManifest?

    public init(directory: URL? = nil, fileManager: FileManager = .default, bundle: Bundle = .main) {
        self.fileManager = fileManager
        self.directory = directory ?? Self.defaultDirectory(fileManager: fileManager, bundle: bundle)
    }

    /// Finds the routing directory both in a normal app bundle and in the
    /// folder-reference layout used by the development project.
    public static func defaultDirectory(fileManager: FileManager = .default, bundle: Bundle = .main) -> URL {
        var candidates: [URL] = []
        // Xcode may copy resource files individually to the top of the
        // bundle (flattened) instead of preserving the `Routing` folder.
        if let manifestURL = bundle.url(forResource: "provinces", withExtension: "json") {
            candidates.append(manifestURL.deletingLastPathComponent())
        }
        if let resourceURL = bundle.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("Routing", isDirectory: true))
            candidates.append(resourceURL.appendingPathComponent("OppenGPX/Resources/Routing", isDirectory: true))
            candidates.append(resourceURL.appendingPathComponent("Resources/Routing", isDirectory: true))
            candidates.append(resourceURL)
        }
        candidates.append(bundle.bundleURL.appendingPathComponent("Contents/Resources/Routing", isDirectory: true))
        candidates.append(bundle.bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true))
        for candidate in candidates {
            let manifest = candidate.appendingPathComponent("provinces.json", isDirectory: false)
            if fileManager.fileExists(atPath: manifest.path) {
                return candidate
            }
        }
        return candidates.first
            ?? URL(fileURLWithPath: "Routing", isDirectory: true)
    }

    public func manifest() throws -> ProvinceManifest {
        if let cachedManifest { return cachedManifest }
        let manifestURL = directory.appendingPathComponent("provinces.json", isDirectory: false)
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            throw OGPXError.manifestMissing(manifestURL)
        }
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(ProvinceManifest.self, from: data)
        cachedManifest = manifest
        return manifest
    }

    public func availableProvinces() throws -> [ProvinceManifestEntry] {
        try manifest().provinces
    }

    public func loadGraph(for code: String) throws -> RoutingGraph {
        let manifest = try manifest()
        guard let entry = manifest.provinces.first(where: {
            $0.code.compare(code, options: .caseInsensitive) == .orderedSame
        }) else {
            throw OGPXError.provinceNotFound(code)
        }
        let fileURL = directory.appendingPathComponent(entry.file, isDirectory: false)
        let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])

        guard data.count == entry.bytes else {
            throw OGPXError.fileSizeMismatch(expected: entry.bytes, actual: data.count)
        }

        let actualChecksum = ProvincePackStoreSupport.sha256Hex(data: data)
        let expectedChecksum = entry.sha256.lowercased()
        guard actualChecksum == expectedChecksum else {
            throw OGPXError.checksumMismatch(expected: expectedChecksum, actual: actualChecksum)
        }

        return try RoutingGraph.load(data: data, expectedProvinceCode: UInt16(entry.plate))
    }
}

public enum ProvincePackStoreSupport {
    public static func sha256Hex(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
