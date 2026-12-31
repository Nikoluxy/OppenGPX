import Foundation

public struct RoutingGraphHeader: Equatable, Sendable {
    public let formatVersion: UInt16
    public let headerSize: UInt16
    public let provinceCode: UInt16
    public let flags: UInt16
    public let dataVersion: UInt32
    public let bounds: GeoBounds
    /// Raw 1e-6 degree bbox used by uint24 node offsets and the grid.
    public let minLatitudeRaw: Int32
    public let minLongitudeRaw: Int32
    public let maxLatitudeRaw: Int32
    public let maxLongitudeRaw: Int32
    public let nodeCount: Int
    public let edgeCount: Int
    public let adjacencyCount: Int
    /// Byte length of the variable-length geometry section.
    public let geometryByteCount: Int
    public let gridColumns: Int
    public let gridRows: Int
    public let nodesOffset: Int
    public let edgesOffset: Int
    public let adjacencyOffset: Int
    public let geometryOffset: Int
    public let indexOffset: Int
    /// Boundary section; `boundaryByteCount == 0` when the pack has none.
    public let boundaryOffset: Int
    public let boundaryByteCount: Int
    /// Display sections; the byte count is 0 when the pack has none (the map then draws the routing geometry).
    public let displayGeometryOffset: Int
    public let displayGeometryByteCount: Int
    public let displayLayerOffset: Int
    public let displayLayerByteCount: Int
}

public struct RoutingNode: Equatable, Sendable {
    public let id: Int
    public let coordinate: GeoPoint
    public let firstAdjacency: Int
    public let adjacencyCount: Int
    /// Connected-component ID; 0 is the largest retained component.
    public let componentID: UInt16
}

public struct RoutingEdge: Equatable, Sendable {
    public let id: Int
    public let nodeA: Int
    public let nodeB: Int
    public let lengthMeters: Double
    public let flags: UInt8
    /// Byte offset into the geometry section.
    public let geometryOffset: Int
    /// Number of stored interior vertices; 0 for flat two-point edges.
    public let geometryCount: Int
    public let highwayClass: OGPXFormat.HighwayClass
    /// Stored surface class (unknown = 0); see docs/OGPX-FORMAT.md.
    public let surfaceClass: OGPXFormat.SurfaceClass

    public var allowsFoot: Bool { flags & OGPXFormat.EdgeFlag.foot != 0 }
    public var allowsBicycle: Bool { flags & OGPXFormat.EdgeFlag.bicycle != 0 }
    /// Traversable only from `nodeA` to `nodeB`.
    public var isOneway: Bool { flags & OGPXFormat.EdgeFlag.oneway != 0 }
    public var hasSteps: Bool { flags & OGPXFormat.EdgeFlag.steps != 0 }
    /// Bicycles may ride against the oneway direction.
    public var hasOnewayBicycleException: Bool {
        flags & OGPXFormat.EdgeFlag.onewayBicycleException != 0
    }
}

public struct RoutingAdjacency: Equatable, Sendable {
    public let edgeID: Int
    public let otherNode: Int
}

public struct NearestNodeResult: Equatable, Sendable {
    public let nodeID: Int
    public let distanceMeters: Double
}

/// Travel profiles used by `RoutingGraph.canTraverse`. The access rules live
/// in `RoutingProfile`; this enum only selects one of the built-in profiles.
public enum TravelProfile: Sendable {
    case foot
    case bicycle

    public var routingProfile: RoutingProfile {
        switch self {
        case .foot: return .foot
        case .bicycle: return .bicycle
        }
    }
}

/// A memory-mapped, read-only routing graph backed by a single `.ogpx` file.
///
/// All record access goes through one immutable base pointer into the mapped
/// bytes. The bytes are owned by `storage` (an immutable `NSData`; bridging a
/// mapped `Data` does not copy), so the pointer stays valid for the lifetime of
/// the graph. The graph is immutable after `load` and safe to share between
/// tasks; per-query scratch memory lives in `RoutingWorkspace`.
public final class RoutingGraph: @unchecked Sendable {
    public let data: Data
    public let header: RoutingGraphHeader

    private let storage: NSData
    private let base: UnsafeRawPointer
    /// Byte offset of the `gridColumns * gridRows + 1` cell start offsets.
    /// Cell `c` owns node IDs `cellOffset(c) ..< cellOffset(c + 1)`.
    private let cellOffsetsOffset: Int
    /// Longitude scale used for local edge bearings (cos of bbox centre).
    let bearingLongitudeScale: Double
    /// Lazily computed profile components (one entry per distinct profile).
    private let profileComponentLock = NSLock()
    private var profileComponentCache: [ProfileComponents] = []
    private var strongComponentCache: [StrongComponents] = []
    /// The reader of the display sections (made on first use, see `DisplayGeometry.swift`).
    let displayReaderCache = DisplayReaderCache()
    /// The pack's bytes and a pointer to them, for `DisplayGeometryReader` (which keeps the bytes alive, not the graph).
    var storageData: NSData { storage }
    var rawBase: UnsafeRawPointer { base }

    private init(data: Data, storage: NSData, header: RoutingGraphHeader) {
        self.data = data
        self.storage = storage
        self.base = storage.bytes
        self.header = header
        self.cellOffsetsOffset = header.indexOffset
        self.bearingLongitudeScale = cos(header.bounds.center.latitude * .pi / 180.0)
    }

    public var nodeCount: Int { header.nodeCount }
    public var edgeCount: Int { header.edgeCount }
    public var bounds: GeoBounds { header.bounds }

    // MARK: - Loading

    public static func load(data: Data, expectedProvinceCode: UInt16? = nil) throws -> RoutingGraph {
        guard data.count >= OGPXFormat.headerSize else {
            throw OGPXError.fileTooSmall
        }
        let storage = data as NSData
        let raw = UnsafeRawBufferPointer(start: storage.bytes, count: storage.length)

        let magic = [UInt8](raw.prefix(4))
        guard magic == OGPXFormat.magic else {
            throw OGPXError.badMagic
        }

        let version = loadUInt16(raw, OGPXFormat.HeaderOffset.formatVersion)
        guard version == OGPXFormat.currentVersion else {
            throw OGPXError.unsupportedFormatVersion(version)
        }

        let headerSize = loadUInt16(raw, OGPXFormat.HeaderOffset.headerSize)
        guard Int(headerSize) == OGPXFormat.headerSize else {
            throw OGPXError.malformed("unexpected header size \(headerSize)")
        }

        let provinceCode = loadUInt16(raw, OGPXFormat.HeaderOffset.provinceCode)
        if let expectedProvinceCode, provinceCode != expectedProvinceCode {
            throw OGPXError.unexpectedProvinceCode(expected: expectedProvinceCode, actual: provinceCode)
        }

        let flags = loadUInt16(raw, OGPXFormat.HeaderOffset.flags)
        guard (flags & OGPXFormat.HeaderFlag.required) == OGPXFormat.HeaderFlag.required else {
            throw OGPXError.malformed("required header flags missing (got \(flags))")
        }
        let dataVersion = loadUInt32(raw, OGPXFormat.HeaderOffset.dataVersion)
        let minLatitudeRaw = Int32(bitPattern: loadUInt32(raw, OGPXFormat.HeaderOffset.minLatitude))
        let minLongitudeRaw = Int32(bitPattern: loadUInt32(raw, OGPXFormat.HeaderOffset.minLongitude))
        let maxLatitudeRaw = Int32(bitPattern: loadUInt32(raw, OGPXFormat.HeaderOffset.maxLatitude))
        let maxLongitudeRaw = Int32(bitPattern: loadUInt32(raw, OGPXFormat.HeaderOffset.maxLongitude))
        let bounds = GeoBounds(
            minLatitude: Double(minLatitudeRaw) / OGPXFormat.coordinateScale,
            minLongitude: Double(minLongitudeRaw) / OGPXFormat.coordinateScale,
            maxLatitude: Double(maxLatitudeRaw) / OGPXFormat.coordinateScale,
            maxLongitude: Double(maxLongitudeRaw) / OGPXFormat.coordinateScale
        )
        let nodeCount = Int(loadUInt32(raw, OGPXFormat.HeaderOffset.nodeCount))
        let edgeCount = Int(loadUInt32(raw, OGPXFormat.HeaderOffset.edgeCount))
        let adjacencyCount = Int(loadUInt32(raw, OGPXFormat.HeaderOffset.adjacencyCount))
        let geometryByteCount = Int(loadUInt32(raw, OGPXFormat.HeaderOffset.geometryByteCount))
        let gridColumns = Int(loadUInt16(raw, OGPXFormat.HeaderOffset.gridColumns))
        let gridRows = Int(loadUInt16(raw, OGPXFormat.HeaderOffset.gridRows))
        let nodesOffset = Int(loadUInt64(raw, OGPXFormat.HeaderOffset.nodesOffset))
        let edgesOffset = Int(loadUInt64(raw, OGPXFormat.HeaderOffset.edgesOffset))
        let adjacencyOffset = Int(loadUInt64(raw, OGPXFormat.HeaderOffset.adjacencyOffset))
        let geometryOffset = Int(loadUInt64(raw, OGPXFormat.HeaderOffset.geometryOffset))
        let indexOffset = Int(loadUInt64(raw, OGPXFormat.HeaderOffset.indexOffset))
        let boundaryByteCount = Int(loadUInt32(raw, OGPXFormat.HeaderOffset.boundaryByteCount))
        let boundaryOffset = Int(loadUInt64(raw, OGPXFormat.HeaderOffset.boundaryOffset))
        let displayGeometryByteCount = Int(loadUInt32(raw, OGPXFormat.HeaderOffset.displayGeometryByteCount))
        let displayLayerByteCount = Int(loadUInt32(raw, OGPXFormat.HeaderOffset.displayLayerByteCount))
        let displayGeometryOffset = Int(loadUInt64(raw, OGPXFormat.HeaderOffset.displayGeometryOffset))
        let displayLayerOffset = Int(loadUInt64(raw, OGPXFormat.HeaderOffset.displayLayerOffset))

        guard nodeCount > 0, edgeCount > 0, gridColumns > 0, gridRows > 0 else {
            throw OGPXError.malformed("empty graph or grid")
        }
        guard nodeCount < Int(Int32.max), edgeCount < Int(Int32.max / 2) else {
            throw OGPXError.malformed("graph too large for 32-bit routing state IDs")
        }

        let cells = gridColumns * gridRows
        let minimumSize = indexOffset + 4 * (cells + 1)
        guard data.count >= minimumSize else {
            throw OGPXError.malformed("file is truncated (need \(minimumSize) bytes, have \(data.count))")
        }
        // The sections after the grid index follow one another without gaps (boundary, display geometry, display layer) and the file
        // ends with the last one. A section is present exactly when its flag is set.
        var position = minimumSize
        if flags & OGPXFormat.HeaderFlag.boundary != 0 {
            guard boundaryOffset == position, boundaryByteCount > 8 else {
                throw OGPXError.malformed("invalid boundary section")
            }
            position += boundaryByteCount
        } else {
            guard boundaryOffset == 0, boundaryByteCount == 0 else {
                throw OGPXError.malformed("boundary fields set without the boundary flag")
            }
        }
        if flags & OGPXFormat.HeaderFlag.displayGeometry != 0 {
            let blocks = (edgeCount + OGPXFormat.displayIndexBlock - 1) / OGPXFormat.displayIndexBlock
            guard displayGeometryOffset == position, displayGeometryByteCount >= 4 * (blocks + 1) + edgeCount else {
                throw OGPXError.malformed("invalid display geometry section")
            }
            position += displayGeometryByteCount
        } else {
            guard displayGeometryOffset == 0, displayGeometryByteCount == 0 else {
                throw OGPXError.malformed("display geometry fields set without the flag")
            }
        }
        if flags & OGPXFormat.HeaderFlag.displayLayer != 0 {
            guard displayLayerOffset == position, displayLayerByteCount > OGPXFormat.displayLayerHeaderSize else {
                throw OGPXError.malformed("invalid display layer section")
            }
            position += displayLayerByteCount
        } else {
            guard displayLayerOffset == 0, displayLayerByteCount == 0 else {
                throw OGPXError.malformed("display layer fields set without the flag")
            }
        }
        guard data.count == position else {
            throw OGPXError.malformed("file size does not match its sections (need \(position) bytes, have \(data.count))")
        }
        guard nodesOffset == OGPXFormat.headerSize,
              edgesOffset >= nodesOffset + OGPXFormat.nodeRecordSize * nodeCount,
              adjacencyOffset >= edgesOffset + OGPXFormat.edgeRecordSize * edgeCount,
              geometryOffset >= adjacencyOffset + OGPXFormat.adjacencyRecordSize * adjacencyCount,
              indexOffset >= geometryOffset + geometryByteCount
        else {
            throw OGPXError.malformed("invalid section offsets")
        }

        guard loadUInt32(raw, indexOffset) == 0,
              Int(loadUInt32(raw, indexOffset + 4 * cells)) == nodeCount else {
            throw OGPXError.malformed("grid index does not cover every node")
        }
        var previous: UInt32 = 0
        for cell in 1...cells {
            let value = loadUInt32(raw, indexOffset + 4 * cell)
            guard value >= previous else {
                throw OGPXError.malformed("grid cell offsets are not monotonic at cell \(cell - 1)")
            }
            previous = value
        }

        let header = RoutingGraphHeader(
            formatVersion: version,
            headerSize: headerSize,
            provinceCode: provinceCode,
            flags: flags,
            dataVersion: dataVersion,
            bounds: bounds,
            minLatitudeRaw: minLatitudeRaw,
            minLongitudeRaw: minLongitudeRaw,
            maxLatitudeRaw: maxLatitudeRaw,
            maxLongitudeRaw: maxLongitudeRaw,
            nodeCount: nodeCount,
            edgeCount: edgeCount,
            adjacencyCount: adjacencyCount,
            geometryByteCount: geometryByteCount,
            gridColumns: gridColumns,
            gridRows: gridRows,
            nodesOffset: nodesOffset,
            edgesOffset: edgesOffset,
            adjacencyOffset: adjacencyOffset,
            geometryOffset: geometryOffset,
            indexOffset: indexOffset,
            boundaryOffset: boundaryOffset,
            boundaryByteCount: boundaryByteCount,
            displayGeometryOffset: displayGeometryOffset,
            displayGeometryByteCount: displayGeometryByteCount,
            displayLayerOffset: displayLayerOffset,
            displayLayerByteCount: displayLayerByteCount
        )
        return RoutingGraph(data: data, storage: storage, header: header)
    }

    public static func load(contentsOf url: URL, expectedProvinceCode: UInt16? = nil) throws -> RoutingGraph {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        return try load(data: data, expectedProvinceCode: expectedProvinceCode)
    }

    // MARK: - Public records

    public func node(at id: Int) -> RoutingNode {
        precondition(id >= 0 && id < nodeCount, "node id out of range")
        let offset = header.nodesOffset + OGPXFormat.nodeRecordSize * id
        return RoutingNode(
            id: id,
            coordinate: coordinate(at: id),
            firstAdjacency: Int(u32(offset + OGPXFormat.NodeOffset.firstAdjacency)),
            adjacencyCount: Int(u32(offset + OGPXFormat.NodeOffset.adjacencyCount)),
            componentID: u16(offset + OGPXFormat.NodeOffset.componentID)
        )
    }

    public func coordinate(at id: Int) -> GeoPoint {
        precondition(id >= 0 && id < nodeCount, "node id out of range")
        return point(latitudeRaw: nodeLatitudeRaw(id), longitudeRaw: nodeLongitudeRaw(id))
    }

    public func componentID(ofNode id: Int) -> UInt16 {
        precondition(id >= 0 && id < nodeCount, "node id out of range")
        return nodeComponent(id)
    }

    /// Weakly connected components restricted to the edges `profile` can use.
    /// Computed on first request for each profile and cached for the lifetime
    /// of the graph; concurrent callers wait for the single computation.
    public func profileComponents(for profile: RoutingProfile) -> ProfileComponents {
        profileComponentLock.lock()
        defer { profileComponentLock.unlock() }
        if let cached = profileComponentCache.first(where: { $0.profile == profile }) { return cached }
        let computed = ProfileComponents(graph: self, profile: profile)
        profileComponentCache.append(computed)
        return computed
    }

    /// Strongly connected components over the directed edges `profile` can
    /// traverse (see `StrongComponents`). Lazy and cached like `profileComponents`;
    /// for profiles that ignore oneway they equal the weak components.
    public func strongComponents(for profile: RoutingProfile) -> StrongComponents {
        let weak = profileComponents(for: profile)
        profileComponentLock.lock()
        defer { profileComponentLock.unlock() }
        if let cached = strongComponentCache.first(where: { $0.profile == profile }) { return cached }
        let computed = StrongComponents(graph: self, profile: profile, weak: weak)
        strongComponentCache.append(computed)
        return computed
    }

    public func edge(at id: Int) -> RoutingEdge {
        precondition(id >= 0 && id < edgeCount, "edge id out of range")
        let offset = edgeRecordOffset(id)
        return RoutingEdge(
            id: id,
            nodeA: Int(u32(offset + OGPXFormat.EdgeOffset.nodeA)),
            nodeB: Int(u32(offset + OGPXFormat.EdgeOffset.nodeB)),
            lengthMeters: Double(f32(offset + OGPXFormat.EdgeOffset.lengthMeters)),
            flags: u8(offset + OGPXFormat.EdgeOffset.flags),
            geometryOffset: Int(u32(offset + OGPXFormat.EdgeOffset.geometryOffset)),
            geometryCount: Int(u16(offset + OGPXFormat.EdgeOffset.geometryCount)),
            highwayClass: OGPXFormat.HighwayClass(rawValue: u8(offset + OGPXFormat.EdgeOffset.highwayClass)) ?? .unknown,
            surfaceClass: OGPXFormat.SurfaceClass(rawValue: u8(offset + OGPXFormat.EdgeOffset.surfaceClass)) ?? .unknown
        )
    }

    public func edgeFlags(at id: Int) -> UInt8 {
        precondition(id >= 0 && id < edgeCount, "edge id out of range")
        return u8(edgeRecordOffset(id) + OGPXFormat.EdgeOffset.flags)
    }

    public func edgeLength(at id: Int) -> Double {
        precondition(id >= 0 && id < edgeCount, "edge id out of range")
        return Double(f32(edgeRecordOffset(id) + OGPXFormat.EdgeOffset.lengthMeters))
    }

    public func adjacency(at index: Int) -> RoutingAdjacency {
        precondition(index >= 0 && index < header.adjacencyCount, "adjacency index out of range")
        let offset = header.adjacencyOffset + OGPXFormat.adjacencyRecordSize * index
        return RoutingAdjacency(edgeID: Int(u32(offset)), otherNode: Int(u32(offset + 4)))
    }

    /// Full edge polyline `[nodeA, interior..., nodeB]`.
    public func geometry(forEdge id: Int) -> [GeoPoint] {
        precondition(id >= 0 && id < edgeCount, "edge id out of range")
        var points: [GeoPoint] = []
        appendGeometry(ofEdge: id, forward: true, skipFirst: false, to: &points)
        return points
    }

    /// Appends the edge polyline in travel direction. `skipFirst` drops the
    /// first vertex (used when concatenating route legs).
    public func appendGeometry(ofEdge id: Int, forward: Bool, skipFirst: Bool, to points: inout [GeoPoint]) {
        precondition(id >= 0 && id < edgeCount, "edge id out of range")
        let record = edgeRecordOffset(id)
        let nodeA = Int(u32(record + OGPXFormat.EdgeOffset.nodeA))
        let nodeB = Int(u32(record + OGPXFormat.EdgeOffset.nodeB))
        let count = Int(u16(record + OGPXFormat.EdgeOffset.geometryCount))
        var vertices: [GeoPoint] = []
        vertices.reserveCapacity(count + 2)
        vertices.append(coordinate(at: nodeA))
        if count > 0 {
            var byteOffset = header.geometryOffset + Int(u32(record + OGPXFormat.EdgeOffset.geometryOffset))
            var latitudeRaw = Int(u24(byteOffset)) + Int(header.minLatitudeRaw)
            var longitudeRaw = Int(u24(byteOffset + 3)) + Int(header.minLongitudeRaw)
            byteOffset += OGPXFormat.geometryFirstSize
            vertices.append(point(latitudeRaw: latitudeRaw, longitudeRaw: longitudeRaw))
            for _ in 1..<max(count, 1) {
                advanceGeometry(&byteOffset, &latitudeRaw, &longitudeRaw)
                vertices.append(point(latitudeRaw: latitudeRaw, longitudeRaw: longitudeRaw))
            }
        }
        vertices.append(coordinate(at: nodeB))
        if !forward { vertices.reverse() }
        points.append(contentsOf: skipFirst ? vertices.dropFirst() : vertices[...])
    }

    // MARK: - Edge bearings

    // Bearings are in degrees (0 = north, clockwise, range -180...180). Flat edges use the two node coordinates;
    // edges with geometry use the first and last interior vertex. A zero-length segment yields `nan`.

    /// Heading when leaving the departure node of `edge` in travel direction.
    @inline(__always)
    public func departureBearing(edge id: Int, forward: Bool) -> Double {
        forward ? startBearing(edge: id) : reversed(endBearing(edge: id))
    }

    /// Heading when arriving at the head node of `edge` in travel direction.
    @inline(__always)
    public func arrivalBearing(edge id: Int, forward: Bool) -> Double {
        forward ? endBearing(edge: id) : reversed(startBearing(edge: id))
    }

    @inline(__always)
    private func reversed(_ bearing: Double) -> Double {
        bearing > 0 ? bearing - 180.0 : bearing + 180.0   // nan stays nan
    }

    @inline(__always)
    func startBearing(edge id: Int) -> Double {
        let record = edgeRecordOffset(id)
        let nodeA = Int(u32(record + OGPXFormat.EdgeOffset.nodeA))
        let fromLat = Int(nodeLatitudeRaw(nodeA))
        let fromLon = Int(nodeLongitudeRaw(nodeA))
        let count = Int(u16(record + OGPXFormat.EdgeOffset.geometryCount))
        if count == 0 {
            let nodeB = Int(u32(record + OGPXFormat.EdgeOffset.nodeB))
            return bearing(fromLat, fromLon, Int(nodeLatitudeRaw(nodeB)), Int(nodeLongitudeRaw(nodeB)))
        }
        let byteOffset = header.geometryOffset + Int(u32(record + OGPXFormat.EdgeOffset.geometryOffset))
        return bearing(fromLat, fromLon,
                       Int(u24(byteOffset)) + Int(header.minLatitudeRaw),
                       Int(u24(byteOffset + 3)) + Int(header.minLongitudeRaw))
    }

    @inline(__always)
    func endBearing(edge id: Int) -> Double {
        let record = edgeRecordOffset(id)
        let nodeB = Int(u32(record + OGPXFormat.EdgeOffset.nodeB))
        let toLat = Int(nodeLatitudeRaw(nodeB))
        let toLon = Int(nodeLongitudeRaw(nodeB))
        let count = Int(u16(record + OGPXFormat.EdgeOffset.geometryCount))
        if count == 0 {
            let nodeA = Int(u32(record + OGPXFormat.EdgeOffset.nodeA))
            return bearing(Int(nodeLatitudeRaw(nodeA)), Int(nodeLongitudeRaw(nodeA)), toLat, toLon)
        }
        // Decode to the last interior vertex.
        var byteOffset = header.geometryOffset + Int(u32(record + OGPXFormat.EdgeOffset.geometryOffset))
        var latitudeRaw = Int(u24(byteOffset)) + Int(header.minLatitudeRaw)
        var longitudeRaw = Int(u24(byteOffset + 3)) + Int(header.minLongitudeRaw)
        byteOffset += OGPXFormat.geometryFirstSize
        var remaining = count - 1
        while remaining > 0 {
            advanceGeometry(&byteOffset, &latitudeRaw, &longitudeRaw)
            remaining -= 1
        }
        return bearing(latitudeRaw, longitudeRaw, toLat, toLon)
    }

    @inline(__always)
    private func bearing(_ fromLat: Int, _ fromLon: Int, _ toLat: Int, _ toLon: Int) -> Double {
        let dy = Double(toLat - fromLat)
        let dx = Double(toLon - fromLon) * bearingLongitudeScale
        if dx == 0 && dy == 0 { return .nan }
        return atan2(dx, dy) * (180.0 / .pi)
    }

    // MARK: - Access rules

    /// Whether `profile` may traverse `edgeID` starting at `nodeID`.
    /// Delegates to `RoutingProfile.canTraverse`, the single place that applies
    /// access, oneway, bicycle-exception and steps rules.
    public func canTraverse(edgeID: Int, from nodeID: Int, profile: TravelProfile) -> Bool {
        guard edgeID >= 0, edgeID < edgeCount else { return false }
        let record = edgeRecordOffset(edgeID)
        let nodeA = Int(u32(record + OGPXFormat.EdgeOffset.nodeA))
        let nodeB = Int(u32(record + OGPXFormat.EdgeOffset.nodeB))
        guard nodeA == nodeID || nodeB == nodeID else { return false }
        let flags = u8(record + OGPXFormat.EdgeOffset.flags)
        return profile.routingProfile.canTraverse(flags: flags, forward: nodeA == nodeID)
    }

    // MARK: - Nearest node

    /// Finds the nearest graph node using the embedded grid index.
    public func nearestNode(to point: GeoPoint, maxDistanceMeters: Double = .infinity) -> NearestNodeResult? {
        nearestNode(to: point, componentID: nil, maxDistanceMeters: maxDistanceMeters)
    }

    /// Finds the nearest node that belongs to a specific connected component.
    public func nearestNode(
        to point: GeoPoint,
        inComponent componentID: UInt16,
        maxDistanceMeters: Double = .infinity
    ) -> NearestNodeResult? {
        nearestNode(to: point, componentID: componentID, maxDistanceMeters: maxDistanceMeters)
    }

    /// Finds the nearest node that `profile` can use (at least one usable
    /// incident edge). `profileComponentID` restricts the result to one weak
    /// profile component; `strongComponentID` to one strong component (mutual
    /// reachability) and takes precedence.
    public func nearestNode(
        to point: GeoPoint,
        profile: RoutingProfile,
        profileComponentID: Int32? = nil,
        strongComponentID: Int32? = nil,
        maxDistanceMeters: Double = .infinity
    ) -> NearestNodeResult? {
        let weak = profileComponents(for: profile)
        if let strongComponentID {
            let strong = strongComponents(for: profile)
            return withExtendedLifetime(strong) {
                nearestNode(to: point, componentID: nil, componentIDs: strong.idPointer,
                            requiredComponent: strongComponentID, maxDistanceMeters: maxDistanceMeters)
            }
        }
        return withExtendedLifetime(weak) {
            nearestNode(to: point, componentID: nil, componentIDs: weak.idPointer,
                        requiredComponent: profileComponentID, maxDistanceMeters: maxDistanceMeters)
        }
    }

    /// Snap with an already fetched `StrongComponents` (no cache lookup, no lock):
    /// the nearest node whose strong component is `componentID`. For hot loops.
    public func nearestNode(
        to point: GeoPoint,
        strongComponents: StrongComponents,
        componentID: Int32,
        maxDistanceMeters: Double = .infinity
    ) -> NearestNodeResult? {
        withExtendedLifetime(strongComponents) {
            nearestNode(to: point, componentID: nil, componentIDs: strongComponents.idPointer,
                        requiredComponent: componentID, maxDistanceMeters: maxDistanceMeters)
        }
    }

    /// Result of `nearestRoad`: distance in metres and the unit direction
    /// (east, north) of the nearest road segment (the sign is arbitrary).
    public struct RoadMatch: Equatable, Sendable {
        public let edgeID: Int
        public let distanceMeters: Double
        public let directionEast: Double
        public let directionNorth: Double
        /// `distanceMeters` plus the orientation penalty (equal to the distance
        /// when no tangent was given). This is the quantity that was minimised.
        public let cost: Double
    }

    /// Nearest road polyline segment to `point` among edges whose end nodes both
    /// belong to strong component `componentID`, or `nil` if none lies within
    /// `maxDistanceMeters`. Edges are found through their end nodes, so an edge is
    /// seen only if one end node is within `maxDistanceMeters + edgeReachMeters`
    /// of the point (long rural edges further out are missed). Local
    /// equirectangular metric around `point`.
    ///
    /// With a `tangent` (unit vector east/north) the winner minimises `distance +
    /// orientationMeters × |sin Δθ|` (oriented chamfer) among segments within
    /// `maxDistanceMeters`, so a road that runs along the tangent beats a cross
    /// street at the same distance.
    public func nearestRoad(
        to point: GeoPoint,
        strongComponents: StrongComponents,
        componentID: Int32,
        maxDistanceMeters: Double,
        edgeReachMeters: Double = 250,
        tangentEast: Double = 0,
        tangentNorth: Double = 0,
        orientationMeters: Double = 0
    ) -> RoadMatch? {
        guard point.latitude.isFinite, point.longitude.isFinite, maxDistanceMeters >= 0 else { return nil }
        let metersPerDegreeLatitude = GeoMath.earthRadiusMeters * .pi / 180.0
        let metersPerDegreeLongitude = metersPerDegreeLatitude * cos(point.latitude * .pi / 180.0)
        let reach = maxDistanceMeters + edgeReachMeters
        let low = gridCell(containing: GeoPoint(latitude: point.latitude - reach / metersPerDegreeLatitude,
                                                longitude: point.longitude - reach / metersPerDegreeLongitude))
        let high = gridCell(containing: GeoPoint(latitude: point.latitude + reach / metersPerDegreeLatitude,
                                                 longitude: point.longitude + reach / metersPerDegreeLongitude))
        let ids = strongComponents.idPointer
        var best = Double.infinity            // best cost
        var bestDistance = Double.infinity
        var bestDirection = (0.0, 0.0)
        var bestEdge = -1
        var buffer: [GeoPoint] = []

        @inline(__always) func local(_ latitude: Double, _ longitude: Double) -> (Double, Double) {
            ((longitude - point.longitude) * metersPerDegreeLongitude, (latitude - point.latitude) * metersPerDegreeLatitude)
        }
        @inline(__always) func nodeLocal(_ node: Int) -> (Double, Double) {
            local(Double(nodeLatitudeRaw(node)) / OGPXFormat.coordinateScale,
                  Double(nodeLongitudeRaw(node)) / OGPXFormat.coordinateScale)
        }
        @inline(__always) func passes(_ node: Int) -> Bool {
            let (x, y) = nodeLocal(node)
            return abs(x) <= reach && abs(y) <= reach
        }
        @inline(__always) func consider(_ edgeID: Int, _ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) {
            let dx = bx - ax, dy = by - ay
            let lengthSquared = dx * dx + dy * dy
            let t = lengthSquared > 0 ? min(max(-(ax * dx + ay * dy) / lengthSquared, 0), 1) : 0
            let x = ax + t * dx, y = ay + t * dy
            let distance = (x * x + y * y).squareRoot()
            guard distance <= maxDistanceMeters, lengthSquared > 0 else { return }
            let length = lengthSquared.squareRoot()
            let east = dx / length, north = dy / length
            let cost = distance + orientationMeters * abs(tangentEast * north - tangentNorth * east)
            if cost < best {
                best = cost
                bestDistance = distance
                bestEdge = edgeID
                bestDirection = (east, north)
            }
        }

        for row in low.row...high.row {
            for column in low.column...high.column {
                for node in nodeRange(inCell: row * header.gridColumns + column) where ids[node] == componentID && passes(node) {
                    let (first, count) = nodeAdjacency(node)
                    let (ax, ay) = nodeLocal(node)
                    for index in first..<(first + count) {
                        let other = adjacencyOther(index)
                        guard ids[other] == componentID else { continue }
                        if other < node, passes(other) { continue }        // handled from the other end
                        let edgeID = adjacencyEdge(index)
                        if u16(edgeRecordOffset(edgeID) + OGPXFormat.EdgeOffset.geometryCount) == 0 {
                            let (bx, by) = nodeLocal(other)
                            consider(edgeID, ax, ay, bx, by)
                        } else {
                            buffer.removeAll(keepingCapacity: true)
                            appendGeometry(ofEdge: edgeID, forward: true, skipFirst: false, to: &buffer)
                            var previous = local(buffer[0].latitude, buffer[0].longitude)
                            for vertex in buffer.dropFirst() {
                                let next = local(vertex.latitude, vertex.longitude)
                                consider(edgeID, previous.0, previous.1, next.0, next.1)
                                previous = next
                            }
                        }
                    }
                }
            }
        }
        guard bestEdge >= 0 else { return nil }
        return RoadMatch(edgeID: bestEdge, distanceMeters: bestDistance, directionEast: bestDirection.0,
                         directionNorth: bestDirection.1, cost: best)
    }

    /// Grid cell (row, column) containing `point`, clamped to the grid.
    public func gridCell(containing point: GeoPoint) -> (row: Int, column: Int) {
        let clampedLatitude = min(max(point.latitude, header.bounds.minLatitude), header.bounds.maxLatitude)
        let clampedLongitude = min(max(point.longitude, header.bounds.minLongitude), header.bounds.maxLongitude)
        let latitudeRaw = Int((clampedLatitude * OGPXFormat.coordinateScale).rounded())
        let longitudeRaw = Int((clampedLongitude * OGPXFormat.coordinateScale).rounded())
        let spanLatitudeRaw = max(Int(header.maxLatitudeRaw) - Int(header.minLatitudeRaw), 1)
        let spanLongitudeRaw = max(Int(header.maxLongitudeRaw) - Int(header.minLongitudeRaw), 1)
        let column = min(max((longitudeRaw - Int(header.minLongitudeRaw)) * header.gridColumns / spanLongitudeRaw, 0),
                         header.gridColumns - 1)
        let row = min(max((latitudeRaw - Int(header.minLatitudeRaw)) * header.gridRows / spanLatitudeRaw, 0),
                      header.gridRows - 1)
        return (row, column)
    }

    /// Number of nodes stored in grid cell `(row, column)`.
    public func nodeCount(inRow row: Int, column: Int) -> Int {
        nodeRange(inCell: row * header.gridColumns + column).count
    }

    /// Finds the nearest node in the largest retained component (ID 0).
    public func nearestNodeInLargestComponent(
        to point: GeoPoint,
        maxDistanceMeters: Double = .infinity
    ) -> NearestNodeResult? {
        nearestNode(to: point, componentID: 0, maxDistanceMeters: maxDistanceMeters)
    }

    private func nearestNode(
        to point: GeoPoint,
        componentID: UInt16?,
        componentIDs: UnsafePointer<Int32>? = nil,
        requiredComponent: Int32? = nil,
        maxDistanceMeters: Double
    ) -> NearestNodeResult? {
        guard point.latitude.isFinite, point.longitude.isFinite else { return nil }
        guard maxDistanceMeters >= 0, !maxDistanceMeters.isNaN else { return nil }
        guard nodeCount > 0 else { return nil }
        let bounds = header.bounds
        let spanLatitude = bounds.maxLatitude - bounds.minLatitude
        let spanLongitude = bounds.maxLongitude - bounds.minLongitude
        guard spanLatitude > 0, spanLongitude > 0 else { return nil }

        let cellLatitude = spanLatitude / Double(header.gridRows)
        let cellLongitude = spanLongitude / Double(header.gridColumns)
        // Integer cell lookup, identical to the writer's placement formula.
        // Clamp before converting so extreme (but finite) inputs cannot trap.
        let clampedLatitude = min(max(point.latitude, bounds.minLatitude), bounds.maxLatitude)
        let clampedLongitude = min(max(point.longitude, bounds.minLongitude), bounds.maxLongitude)
        let latitudeRaw = Int((clampedLatitude * OGPXFormat.coordinateScale).rounded())
        let longitudeRaw = Int((clampedLongitude * OGPXFormat.coordinateScale).rounded())
        let spanLatitudeRaw = Int(header.maxLatitudeRaw) - Int(header.minLatitudeRaw)
        let spanLongitudeRaw = Int(header.maxLongitudeRaw) - Int(header.minLongitudeRaw)
        guard spanLatitudeRaw > 0, spanLongitudeRaw > 0 else { return nil }
        let column = min(max((longitudeRaw - Int(header.minLongitudeRaw)) * header.gridColumns / spanLongitudeRaw, 0),
                         header.gridColumns - 1)
        let row = min(max((latitudeRaw - Int(header.minLatitudeRaw)) * header.gridRows / spanLatitudeRaw, 0),
                      header.gridRows - 1)

        let maxAbsLatitude = max(abs(bounds.maxLatitude), abs(bounds.minLatitude), abs(point.latitude))
        let cosLatitude = cos(maxAbsLatitude * .pi / 180.0)
        // Conservative lower bound: 111_000 m/degree is below the meridional
        // length and cos(max latitude) is the smallest longitude scale.
        let minCellMeters = min(cellLatitude, cellLongitude * cosLatitude) * 111_000.0
        guard minCellMeters > 0 else { return nil }

        var best = NearestAccumulator(point: point, maxAbsLatitude: maxAbsLatitude,
                                      componentID: componentID, componentIDs: componentIDs,
                                      requiredComponent: requiredComponent,
                                      maxDistanceMeters: maxDistanceMeters)
        let gridMaxRing = max(header.gridColumns, header.gridRows)
        let maxRing: Int
        if maxDistanceMeters.isFinite {
            let distanceRing = Int(ceil(maxDistanceMeters / minCellMeters))
            maxRing = min(gridMaxRing, distanceRing)
        } else {
            maxRing = gridMaxRing
        }

        for ring in 0...maxRing {
            if ring == 0 {
                visitCell(row: row, column: column, best: &best)
            } else {
                // Walk only the ring perimeter: top/bottom rows, then the
                // left/right columns without the corners.
                let top = row - ring
                let bottom = row + ring
                let left = column - ring
                let right = column + ring
                let firstColumn = max(0, left)
                let lastColumn = min(header.gridColumns - 1, right)
                if top >= 0 {
                    for cellColumn in firstColumn...lastColumn {
                        visitCell(row: top, column: cellColumn, best: &best)
                    }
                }
                if bottom < header.gridRows {
                    for cellColumn in firstColumn...lastColumn {
                        visitCell(row: bottom, column: cellColumn, best: &best)
                    }
                }
                let firstRow = max(0, top + 1)
                let lastRow = min(header.gridRows - 1, bottom - 1)
                if firstRow <= lastRow {
                    if left >= 0 {
                        for cellRow in firstRow...lastRow {
                            visitCell(row: cellRow, column: left, best: &best)
                        }
                    }
                    if right < header.gridColumns {
                        for cellRow in firstRow...lastRow {
                            visitCell(row: cellRow, column: right, best: &best)
                        }
                    }
                }
            }

            if best.hasCandidate {
                let distance = best.exactBestDistance(graph: self)
                if ring == 0 && distance == 0 { break }
                if ring >= 1 && distance <= Double(ring) * minCellMeters { break }
            } else if maxDistanceMeters.isFinite && Double(ring) * minCellMeters > maxDistanceMeters {
                break
            }
        }
        return best.result(graph: self)
    }

    @inline(__always)
    private func visitCell(row: Int, column: Int, best: inout NearestAccumulator) {
        let cell = row * header.gridColumns + column
        let start = Int(u32(cellOffsetsOffset + 4 * cell))
        let end = Int(u32(cellOffsetsOffset + 4 * (cell + 1)))
        guard start < end else { return }
        // The cell's nodes are the contiguous ID range start..<end.
        for nodeID in start..<end {
            if let componentID = best.componentID, nodeComponent(nodeID) != componentID {
                continue
            }
            if let componentIDs = best.componentIDs {
                let id = componentIDs[nodeID]
                if id < 0 || (best.requiredComponent.map { id != $0 } ?? false) { continue }
            }
            best.consider(nodeID: nodeID,
                          latitudeRaw: nodeLatitudeRaw(nodeID),
                          longitudeRaw: nodeLongitudeRaw(nodeID),
                          graph: self)
        }
    }

    /// Grid cell (row-major index) that contains `nodeID`, using the writer's
    /// integer placement formula.
    public func gridCell(ofNode id: Int) -> Int {
        precondition(id >= 0 && id < nodeCount, "node id out of range")
        let spanLatitudeRaw = Int(header.maxLatitudeRaw) - Int(header.minLatitudeRaw)
        let spanLongitudeRaw = Int(header.maxLongitudeRaw) - Int(header.minLongitudeRaw)
        let column = min(max((Int(nodeLongitudeRaw(id)) - Int(header.minLongitudeRaw)) * header.gridColumns
                             / max(spanLongitudeRaw, 1), 0), header.gridColumns - 1)
        let row = min(max((Int(nodeLatitudeRaw(id)) - Int(header.minLatitudeRaw)) * header.gridRows
                          / max(spanLatitudeRaw, 1), 0), header.gridRows - 1)
        return row * header.gridColumns + column
    }

    /// Node IDs stored in a grid cell form one contiguous range.
    public func nodeRange(inCell cell: Int) -> Range<Int> {
        precondition(cell >= 0 && cell < header.gridColumns * header.gridRows, "cell out of range")
        return Int(u32(cellOffsetsOffset + 4 * cell))..<Int(u32(cellOffsetsOffset + 4 * (cell + 1)))
    }

    // MARK: - Unchecked fast accessors (module internal, used by Router)

    @inline(__always) func nodeRecordOffset(_ id: Int) -> Int {
        header.nodesOffset &+ OGPXFormat.nodeRecordSize &* id
    }

    @inline(__always) func edgeRecordOffset(_ id: Int) -> Int {
        header.edgesOffset &+ OGPXFormat.edgeRecordSize &* id
    }

    @inline(__always) func nodeLatitudeRaw(_ id: Int) -> Int32 {
        Int32(bitPattern: u24(nodeRecordOffset(id) + OGPXFormat.NodeOffset.latitude)) &+ header.minLatitudeRaw
    }

    @inline(__always) func nodeLongitudeRaw(_ id: Int) -> Int32 {
        Int32(bitPattern: u24(nodeRecordOffset(id) + OGPXFormat.NodeOffset.longitude)) &+ header.minLongitudeRaw
    }

    @inline(__always) func nodeComponent(_ id: Int) -> UInt16 {
        u16(nodeRecordOffset(id) + OGPXFormat.NodeOffset.componentID)
    }

    /// `(firstAdjacency, adjacencyCount)` of a node.
    @inline(__always) func nodeAdjacency(_ id: Int) -> (first: Int, count: Int) {
        let offset = nodeRecordOffset(id)
        let first = Int(u32(offset + OGPXFormat.NodeOffset.firstAdjacency))
        let count = Int(u32(offset + OGPXFormat.NodeOffset.adjacencyCount))
        precondition(first >= 0 && count >= 0 && first + count <= header.adjacencyCount,
                     "adjacency range out of bounds")
        return (first, count)
    }

    @inline(__always) func adjacencyEdge(_ index: Int) -> Int {
        let edge = Int(u32(header.adjacencyOffset &+ OGPXFormat.adjacencyRecordSize &* index))
        precondition(edge < header.edgeCount, "adjacency edge out of range")
        return edge
    }

    @inline(__always) func adjacencyOther(_ index: Int) -> Int {
        let node = Int(u32(header.adjacencyOffset &+ OGPXFormat.adjacencyRecordSize &* index &+ 4))
        precondition(node < header.nodeCount, "adjacency node out of range")
        return node
    }

    @inline(__always) func edgeNodeA(_ id: Int) -> Int { Int(u32(edgeRecordOffset(id) + OGPXFormat.EdgeOffset.nodeA)) }
    @inline(__always) func edgeNodeB(_ id: Int) -> Int { Int(u32(edgeRecordOffset(id) + OGPXFormat.EdgeOffset.nodeB)) }

    // MARK: - Binary helpers

    @inline(__always) func u8(_ offset: Int) -> UInt8 {
        base.load(fromByteOffset: offset, as: UInt8.self)
    }

    @inline(__always) func u16(_ offset: Int) -> UInt16 {
        UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    @inline(__always) func u24(_ offset: Int) -> UInt32 {
        UInt32(u8(offset)) | (UInt32(u8(offset + 1)) << 8) | (UInt32(u8(offset + 2)) << 16)
    }

    @inline(__always) func u32(_ offset: Int) -> UInt32 {
        UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always) func f32(_ offset: Int) -> Float {
        Float(bitPattern: u32(offset))
    }

    @inline(__always) private func i16(_ offset: Int) -> Int16 {
        Int16(bitPattern: u16(offset))
    }

    @inline(__always) private func i32(_ offset: Int) -> Int32 {
        Int32(bitPattern: u32(offset))
    }

    @inline(__always)
    private func advanceGeometry(_ byteOffset: inout Int, _ latitudeRaw: inout Int, _ longitudeRaw: inout Int) {
        let deltaLatitude = i16(byteOffset)
        if deltaLatitude == OGPXFormat.geometryEscapeMarker {
            latitudeRaw += Int(i32(byteOffset + 2))
            longitudeRaw += Int(i32(byteOffset + 6))
            byteOffset += OGPXFormat.geometryEscapeSize
        } else {
            latitudeRaw += Int(deltaLatitude)
            longitudeRaw += Int(i16(byteOffset + 2))
            byteOffset += OGPXFormat.geometryDeltaSize
        }
    }

    @inline(__always)
    private func point(latitudeRaw: Int32, longitudeRaw: Int32) -> GeoPoint {
        point(latitudeRaw: Int(latitudeRaw), longitudeRaw: Int(longitudeRaw))
    }

    @inline(__always)
    private func point(latitudeRaw: Int, longitudeRaw: Int) -> GeoPoint {
        GeoPoint(
            latitude: Double(latitudeRaw) / OGPXFormat.coordinateScale,
            longitude: Double(longitudeRaw) / OGPXFormat.coordinateScale
        )
    }
}

/// Nearest-node candidate tracker.
///
/// Candidates are ranked with a squared equirectangular distance scaled by
/// `cos(query latitude)`; haversine is evaluated only for the winner and for
/// near-ties whose order the approximation cannot decide. The relative error of
/// the approximation is bounded by `0.5 * tan(maxLat) * d + O(d^2)` (d in
/// radians); `margin` uses a 4x safety factor, so the result is identical to a
/// pure haversine ranking.
struct NearestAccumulator {
    let queryLatitudeRadians: Double
    let queryLongitudeRadians: Double
    let cosQueryLatitude: Double
    let errorSlope: Double
    let componentID: UInt16?
    /// Optional profile filter: nodes need a usable edge (ID >= 0) and, if
    /// `requiredComponent` is set, must have that component ID.
    let componentIDs: UnsafePointer<Int32>?
    let requiredComponent: Int32?
    let maxDistanceMeters: Double
    let query: GeoPoint

    private(set) var bestNode = -1
    private var bestApprox = Double.infinity   // squared radians
    private var bestExact = Double.nan         // metres; NaN = not computed yet

    init(point: GeoPoint, maxAbsLatitude: Double, componentID: UInt16?,
         componentIDs: UnsafePointer<Int32>? = nil, requiredComponent: Int32? = nil,
         maxDistanceMeters: Double) {
        query = point
        queryLatitudeRadians = point.latitude * .pi / 180.0
        queryLongitudeRadians = point.longitude * .pi / 180.0
        cosQueryLatitude = cos(queryLatitudeRadians)
        errorSlope = 2.0 * tan(min(maxAbsLatitude, 89.0) * .pi / 180.0)
        self.componentID = componentID
        self.componentIDs = componentIDs
        self.requiredComponent = requiredComponent
        self.maxDistanceMeters = maxDistanceMeters
    }

    var hasCandidate: Bool { bestNode >= 0 }

    @inline(__always)
    private func margin(_ approx: Double) -> Double {
        1e-9 + errorSlope * approx.squareRoot() + approx
    }

    @inline(__always)
    private static func degrees(_ raw: Int32) -> Double {
        Double(raw) / OGPXFormat.coordinateScale
    }

    @inline(__always)
    mutating func consider(nodeID: Int, latitudeRaw: Int32, longitudeRaw: Int32, graph: RoutingGraph) {
        let latitude = Self.degrees(latitudeRaw)
        let longitude = Self.degrees(longitudeRaw)
        let dy = latitude * .pi / 180.0 - queryLatitudeRadians
        let dx = (longitude * .pi / 180.0 - queryLongitudeRadians) * cosQueryLatitude
        let approx = dx * dx + dy * dy
        let candidateMargin = margin(approx)
        let candidateDistance = approx.squareRoot()          // radians
        var exact = Double.nan

        if maxDistanceMeters.isFinite {
            let approxMeters = candidateDistance * GeoMath.earthRadiusMeters
            if approxMeters * (1.0 - candidateMargin) > maxDistanceMeters { return }
            if approxMeters * (1.0 + candidateMargin) >= maxDistanceMeters {
                exact = GeoMath.haversineMeters(query, GeoPoint(latitude: latitude, longitude: longitude))
                if exact > maxDistanceMeters { return }
            }
        }

        guard bestNode >= 0 else {
            bestNode = nodeID
            bestApprox = approx
            bestExact = exact
            return
        }
        let bestDistance = bestApprox.squareRoot()
        let bestMargin = margin(bestApprox)
        if candidateDistance * (1.0 - candidateMargin) > bestDistance * (1.0 + bestMargin) {
            return                                           // clearly farther
        }
        if candidateDistance * (1.0 + candidateMargin) < bestDistance * (1.0 - bestMargin) {
            bestNode = nodeID                                // clearly closer
            bestApprox = approx
            bestExact = exact
            return
        }
        // Near-tie: decide with haversine (same rule as brute force: strict <).
        if exact.isNaN {
            exact = GeoMath.haversineMeters(query, GeoPoint(latitude: latitude, longitude: longitude))
        }
        if exact < exactBestDistance(graph: graph) {
            bestNode = nodeID
            bestApprox = approx
            bestExact = exact
        }
    }

    mutating func exactBestDistance(graph: RoutingGraph) -> Double {
        if bestExact.isNaN, bestNode >= 0 {
            bestExact = GeoMath.haversineMeters(query, graph.coordinate(at: bestNode))
        }
        return bestExact
    }

    mutating func result(graph: RoutingGraph) -> NearestNodeResult? {
        guard bestNode >= 0 else { return nil }
        return NearestNodeResult(nodeID: bestNode, distanceMeters: exactBestDistance(graph: graph))
    }
}

// MARK: - Header parsing helpers (bounds are checked by the caller)

private func loadUInt16(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt16 {
    UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
}

private func loadUInt32(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
}

private func loadUInt64(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt64 {
    UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
}
