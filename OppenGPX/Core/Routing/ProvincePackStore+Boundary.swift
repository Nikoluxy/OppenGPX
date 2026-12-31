import Foundation

extension BundledProvincePackStore {
    /// Reads only the outline of a pack (header + boundary section, memory-mapped), for the
    /// province overview map. It checks the file size against the manifest but does **not** verify
    /// the SHA-256 and never touches the node/edge sections, so decoding all 81 outlines reads
    /// about 1.4 MB of the 343 MB. The full verification still happens in `loadGraph(for:)`
    /// before a province is routed on.
    public func loadBoundary(for entry: ProvinceManifestEntry) throws -> PackBoundary {
        let url = directory.appendingPathComponent(entry.file, isDirectory: false)
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard data.count == entry.bytes else {
            throw OGPXError.fileSizeMismatch(expected: entry.bytes, actual: data.count)
        }
        let graph = try RoutingGraph.load(data: data, expectedProvinceCode: UInt16(entry.plate))
        guard let boundary = try graph.readBoundary() else {
            throw OGPXError.malformed("pack \(entry.code) has no boundary section")
        }
        return boundary
    }
}
