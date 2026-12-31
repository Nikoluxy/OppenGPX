import Foundation

/// Reads the two display sections of a pack (`docs/OGPX-FORMAT.md` §11, §12): the display line of every edge and the display layer's
/// polylines. Both are variable-length records, so the reader scans each section once when it is made (a few milliseconds for Istanbul,
/// bounds-checked) and keeps a table of byte offsets: the n-th edge or polyline is then reachable without decoding the ones before it, and
/// reading takes no lock, so many threads (the raster tiles render in parallel) can use one reader. A section that is malformed makes its
/// part of the reader unavailable (`hasEdgeLines` is false, `layerCount` is 0) instead of trapping.
///
/// Get the shared one with `RoutingGraph.displayReader`; it holds the pack's bytes, not the graph.
public final class DisplayGeometryReader: @unchecked Sendable {
    private let storage: NSData
    private let base: UnsafeRawPointer
    private let nodesOffset: Int
    private let edgesOffset: Int
    private let minLatitudeRaw: Int
    private let minLongitudeRaw: Int
    private let edgeSectionOffset: Int
    private let layerSectionOffset: Int

    /// Byte offset (relative to the display geometry section) of every edge's record; empty when the section is absent or damaged.
    private let edgeOffsets: [UInt32]
    /// The display layer: byte offset (relative to its section) and info byte of every polyline, and the origin of the first vertices (grid units).
    private let layerOffsets: [UInt32]
    private let layerInfo: [UInt8]
    private let layerOriginLatitude: Int
    private let layerOriginLongitude: Int

    /// Display lines for every edge are available (the pack has the section and it is well-formed).
    public var hasEdgeLines: Bool { !edgeOffsets.isEmpty }
    /// Number of display-only polylines.
    public var layerCount: Int { layerOffsets.count }

    init(graph: RoutingGraph) {
        let header = graph.header
        storage = graph.storageData
        base = graph.rawBase
        nodesOffset = header.nodesOffset
        edgesOffset = header.edgesOffset
        minLatitudeRaw = Int(header.minLatitudeRaw)
        minLongitudeRaw = Int(header.minLongitudeRaw)
        edgeSectionOffset = header.displayGeometryOffset
        layerSectionOffset = header.displayLayerOffset
        let accessor = SectionScan(base: graph.rawBase)
        if header.displayGeometryByteCount > 0 {
            edgeOffsets = accessor.scanEdges(start: header.displayGeometryOffset, byteCount: header.displayGeometryByteCount, edgeCount: header.edgeCount) ?? []
        } else {
            edgeOffsets = []
        }
        if header.displayLayerByteCount > 0, let table = accessor.scanLayer(start: header.displayLayerOffset, byteCount: header.displayLayerByteCount) {
            layerOffsets = table.offsets
            layerInfo = table.info
            layerOriginLatitude = table.originLatitude
            layerOriginLongitude = table.originLongitude
        } else {
            layerOffsets = []
            layerInfo = []
            layerOriginLatitude = 0
            layerOriginLongitude = 0
        }
    }

    // MARK: Edges

    /// The edge's display line in travel direction, like `RoutingGraph.appendGeometry`: `[nodeA, display vertices..., nodeB]` on the 4e-6 degree grid,
    /// ends at the nodes' own positions. `skipFirst` drops the first vertex (concatenating the edges of a route). Requires `hasEdgeLines`.
    public func appendEdge(_ id: Int, forward: Bool, skipFirst: Bool, to points: inout [GeoPoint]) {
        let record = edgesOffset + OGPXFormat.edgeRecordSize * id
        let nodeA = Int(u32(record + OGPXFormat.EdgeOffset.nodeA))
        let nodeB = Int(u32(record + OGPXFormat.EdgeOffset.nodeB))
        var position = edgeSectionOffset + Int(edgeOffsets[id])
        let first = u8(position)
        position += 1
        var count = Int(first)
        if first == OGPXFormat.displayCountEscape {
            count = Int(u16(position))
            position += 2
        }
        var vertices: [GeoPoint] = []
        vertices.reserveCapacity(count + 2)
        let latitudeA = nodeLatitude(nodeA), longitudeA = nodeLongitude(nodeA)
        vertices.append(GeoPoint(latitude: Double(latitudeA) / OGPXFormat.coordinateScale, longitude: Double(longitudeA) / OGPXFormat.coordinateScale))
        var latitude = (latitudeA + OGPXFormat.displayGridStep / 2) >> 2
        var longitude = (longitudeA + OGPXFormat.displayGridStep / 2) >> 2
        for _ in 0..<count {
            latitude &+= zigzag(readVarint(&position))
            longitude &+= zigzag(readVarint(&position))
            vertices.append(GeoPoint(latitude: Double(latitude) / OGPXFormat.displayGridScale, longitude: Double(longitude) / OGPXFormat.displayGridScale))
        }
        vertices.append(GeoPoint(latitude: Double(nodeLatitude(nodeB)) / OGPXFormat.coordinateScale,
                                 longitude: Double(nodeLongitude(nodeB)) / OGPXFormat.coordinateScale))
        if !forward { vertices.reverse() }
        points.append(contentsOf: skipFirst ? vertices.dropFirst() : vertices[...])
    }

    // MARK: Display layer

    /// The stored highway class of layer polyline `index` (the map's tier follows from it).
    public func layerHighwayClass(at index: Int) -> OGPXFormat.HighwayClass {
        guard index >= 0, index < layerInfo.count else { return .unknown }
        return OGPXFormat.HighwayClass(rawValue: layerInfo[index] & 0x1F) ?? .unknown
    }

    /// Why layer polyline `index` is in the pack.
    public func layerGroup(at index: Int) -> DisplayLayerGroup {
        guard index >= 0, index < layerInfo.count else { return .border }
        return DisplayLayerGroup(rawValue: layerInfo[index] >> 5) ?? .border
    }

    /// Appends all vertices of layer polyline `index` (on the 4e-6 degree grid).
    public func appendLayer(_ index: Int, to points: inout [GeoPoint]) {
        guard index >= 0, index < layerOffsets.count else { return }
        var position = layerSectionOffset + Int(layerOffsets[index]) + 1   // after the info byte
        let count = Int(readVarint(&position))
        var latitude = layerOriginLatitude + Int(u24(position))
        var longitude = layerOriginLongitude + Int(u24(position + 3))
        position += 6
        points.reserveCapacity(points.count + count)
        points.append(GeoPoint(latitude: Double(latitude) / OGPXFormat.displayGridScale, longitude: Double(longitude) / OGPXFormat.displayGridScale))
        for _ in 1..<max(count, 1) {
            latitude &+= zigzag(readVarint(&position))
            longitude &+= zigzag(readVarint(&position))
            points.append(GeoPoint(latitude: Double(latitude) / OGPXFormat.displayGridScale, longitude: Double(longitude) / OGPXFormat.displayGridScale))
        }
    }

    // MARK: Binary access (the tables were validated by the scans, so these stay inside the file)

    @inline(__always) private func u8(_ offset: Int) -> UInt8 { base.load(fromByteOffset: offset, as: UInt8.self) }
    @inline(__always) private func u16(_ offset: Int) -> UInt16 { UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
    @inline(__always) private func u24(_ offset: Int) -> UInt32 { UInt32(u8(offset)) | (UInt32(u8(offset + 1)) << 8) | (UInt32(u8(offset + 2)) << 16) }
    @inline(__always) private func u32(_ offset: Int) -> UInt32 { UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    @inline(__always) private func nodeLatitude(_ id: Int) -> Int { Int(u24(nodesOffset + OGPXFormat.nodeRecordSize * id + OGPXFormat.NodeOffset.latitude)) + minLatitudeRaw }
    @inline(__always) private func nodeLongitude(_ id: Int) -> Int { Int(u24(nodesOffset + OGPXFormat.nodeRecordSize * id + OGPXFormat.NodeOffset.longitude)) + minLongitudeRaw }

    @inline(__always)
    private func readVarint(_ position: inout Int) -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let byte = u8(position)
            position += 1
            result |= UInt64(byte & 0x7F) << (shift & 63)   // a damaged, overlong varint must wrap, not trap
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    @inline(__always)
    private func zigzag(_ value: UInt64) -> Int {
        Int(truncatingIfNeeded: Int64(bitPattern: value >> 1) ^ (0 &- Int64(bitPattern: value & 1)))
    }

    /// The bounds-checked scans that build the tables.
    private struct SectionScan {
        let base: UnsafeRawPointer

        @inline(__always) func u8(_ offset: Int) -> UInt8 { base.load(fromByteOffset: offset, as: UInt8.self) }
        @inline(__always) func u16(_ offset: Int) -> UInt16 { UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
        @inline(__always) func u32(_ offset: Int) -> UInt32 { UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }

        /// Skips `count` varints from `position`, never reading at or past `end`; false when the data ends first.
        func skipVarints(_ count: Int, from position: inout Int, end: Int) -> Bool {
            var remaining = count
            while remaining > 0 {
                guard position < end else { return false }
                if u8(position) & 0x80 == 0 { remaining -= 1 }
                position += 1
            }
            return true
        }

        func scanEdges(start: Int, byteCount: Int, edgeCount: Int) -> [UInt32]? {
            let end = start + byteCount
            let blocks = (edgeCount + OGPXFormat.displayIndexBlock - 1) / OGPXFormat.displayIndexBlock
            let dataStart = start + 4 * (blocks + 1)
            guard dataStart <= end else { return nil }
            var offsets = [UInt32](repeating: 0, count: edgeCount)
            var position = dataStart
            for edge in 0..<edgeCount {
                if edge % OGPXFormat.displayIndexBlock == 0 {
                    // The block index must agree with the records (it is how a reader that does not scan finds an edge).
                    guard Int(u32(start + 4 * (edge / OGPXFormat.displayIndexBlock))) == position - dataStart else { return nil }
                }
                guard position < end else { return nil }
                offsets[edge] = UInt32(position - start)
                let first = u8(position)
                var count = Int(first)
                position += 1
                if first == OGPXFormat.displayCountEscape {
                    guard position + 2 <= end else { return nil }
                    count = Int(u16(position))
                    position += 2
                }
                guard skipVarints(2 * count, from: &position, end: end) else { return nil }
            }
            guard position == end, Int(u32(start + 4 * blocks)) == position - dataStart else { return nil }
            return offsets
        }

        func scanLayer(start: Int, byteCount: Int) -> (offsets: [UInt32], info: [UInt8], originLatitude: Int, originLongitude: Int)? {
            let end = start + byteCount
            guard start + OGPXFormat.displayLayerHeaderSize <= end else { return nil }
            let count = Int(u32(start))
            let originLatitude = Int(Int32(bitPattern: u32(start + 4)))
            let originLongitude = Int(Int32(bitPattern: u32(start + 8)))
            guard count > 0, count <= (end - start) / 4 else { return nil }
            var offsets: [UInt32] = []
            var info: [UInt8] = []
            offsets.reserveCapacity(count)
            info.reserveCapacity(count)
            var position = start + OGPXFormat.displayLayerHeaderSize
            for _ in 0..<count {
                guard position + 2 <= end else { return nil }
                offsets.append(UInt32(position - start))
                info.append(u8(position))
                position += 1
                // Vertex count: a LEB128 value of at most five bytes here.
                var vertices = 0
                var shift = 0
                var finished = false
                while position < end, shift < 35 {
                    let byte = u8(position)
                    position += 1
                    vertices |= Int(byte & 0x7F) << shift
                    shift += 7
                    if byte & 0x80 == 0 { finished = true; break }
                }
                guard finished, vertices >= 2, position + 6 <= end else { return nil }
                position += 6
                guard skipVarints(2 * (vertices - 1), from: &position, end: end) else { return nil }
            }
            guard position == end else { return nil }
            return (offsets, info, originLatitude, originLongitude)
        }
    }
}

extension RoutingGraph {
    /// Whether the pack carries the display geometry section (flag 0x0040).
    public var hasDisplayGeometry: Bool { header.displayGeometryByteCount > 0 }

    /// Whether the pack carries the display layer section (flag 0x0080).
    public var hasDisplayLayer: Bool { header.displayLayerByteCount > 0 }

    /// The reader of the display sections, made on first use and shared (nil when the pack has neither section). Hold on to it when reading many
    /// lines: the graph's own `appendDisplayGeometry` looks it up under a lock on every call.
    public var displayReader: DisplayGeometryReader? {
        guard hasDisplayGeometry || hasDisplayLayer else { return nil }
        return displayReaderCache.reader { DisplayGeometryReader(graph: self) }
    }

    /// The edge's display line in travel direction, like `appendGeometry`: `[nodeA, display vertices..., nodeB]` on the 4e-6 degree grid, ends at the
    /// nodes' own positions. `skipFirst` drops the first vertex (concatenating the edges of a route). A pack without the display section (or with a
    /// damaged one) gives the routing geometry.
    public func appendDisplayGeometry(ofEdge id: Int, forward: Bool, skipFirst: Bool, to points: inout [GeoPoint]) {
        precondition(id >= 0 && id < edgeCount, "edge id out of range")
        guard let reader = displayReader, reader.hasEdgeLines else {
            appendGeometry(ofEdge: id, forward: forward, skipFirst: skipFirst, to: &points)
            return
        }
        reader.appendEdge(id, forward: forward, skipFirst: skipFirst, to: &points)
    }

    /// The edge's full display line `[nodeA, ..., nodeB]`.
    public func displayGeometry(forEdge id: Int) -> [GeoPoint] {
        var points: [GeoPoint] = []
        appendDisplayGeometry(ofEdge: id, forward: true, skipFirst: false, to: &points)
        return points
    }

    /// Number of display-only polylines (0 without the section, or when it is damaged).
    public var displayLayerCount: Int { displayReader?.layerCount ?? 0 }

    /// The stored highway class of layer polyline `index`.
    public func displayLayerHighwayClass(at index: Int) -> OGPXFormat.HighwayClass { displayReader?.layerHighwayClass(at: index) ?? .unknown }

    /// Why layer polyline `index` is in the pack.
    public func displayLayerGroup(at index: Int) -> DisplayLayerGroup { displayReader?.layerGroup(at: index) ?? .border }

    /// Appends all vertices of layer polyline `index`.
    public func appendDisplayLayerGeometry(at index: Int, to points: inout [GeoPoint]) { displayReader?.appendLayer(index, to: &points) }
}

/// Holds the display reader of one graph (made once, under a lock).
final class DisplayReaderCache: @unchecked Sendable {
    private let lock = NSLock()
    private var made: DisplayGeometryReader?

    func reader(make: () -> DisplayGeometryReader) -> DisplayGeometryReader {
        lock.lock()
        defer { lock.unlock() }
        if let made { return made }
        let reader = make()
        made = reader
        return reader
    }
}
