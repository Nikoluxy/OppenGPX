import Foundation

/// Per-component raster of "how far is the nearest road and in which direction
/// does it run", at about 50 m resolution. It makes the oriented
/// chamfer alignment score an array lookup, so every 50 m placement of the whole
/// province can be scored (see `FieldPlacer`).
///
/// Cell `(column, row)` covers `x = minX + column × cellMeters ...`, `y = minY +
/// row × cellMeters ...` in a local equirectangular plane around `plane.origin`
/// (x east, y north). Per cell: the distance from the cell centre to the nearest
/// road segment of the component, quantised to `radius / 254` metres (255 = no
/// road within `radius`), and that segment's direction as an angle in `[0, π)`
/// quantised to 256 steps. Roads are the edges whose end nodes both belong to
/// the component; the raster spans the component's node bounding box plus
/// `radius`.
final class DistanceField: @unchecked Sendable {
    static let noRoad: UInt8 = 255

    let plane: LocalPlane
    let cellMeters: Double
    let radius: Double
    let component: Int32
    let columns: Int
    let rows: Int
    let minX: Double
    let minY: Double
    /// Metres per distance step.
    let distanceStep: Double
    let distance: UnsafeMutablePointer<UInt8>
    let direction: UnsafeMutablePointer<UInt8>

    /// Unit direction (east, north) per direction code.
    static let directionEast: [Float] = (0..<256).map { Float(cos(Double($0) * .pi / 256)) }
    static let directionNorth: [Float] = (0..<256).map { Float(sin(Double($0) * .pi / 256)) }

    var allocatedBytes: Int { Self.rasterBytesPerCell * columns * rows }

    init?(graph: RoutingGraph, strong: StrongComponents, component: Int32, radius: Double, cellMeters: Double) {
        self.component = component
        self.radius = radius
        self.cellMeters = cellMeters
        distanceStep = radius / 254.0
        let ids = strong.idPointer

        guard let extent = Self.extent(graph: graph, strong: strong, component: component, radius: radius,
                                       cellMeters: cellMeters) else { return nil }
        plane = extent.plane
        minX = extent.minX
        minY = extent.minY
        columns = extent.columns
        rows = extent.rows
        let count = columns * rows
        distance = .allocate(capacity: count)
        distance.initialize(repeating: Self.noRoad, count: count)
        direction = .allocate(capacity: count)
        direction.initialize(repeating: 0, count: count)

        // Splat every road segment of the component into the cells within `radius`.
        var buffer: [GeoPoint] = []
        for edgeID in 0..<graph.edgeCount {
            let a = graph.edgeNodeA(edgeID), b = graph.edgeNodeB(edgeID)
            guard ids[a] == component, ids[b] == component else { continue }
            if graph.edge(at: edgeID).geometryCount == 0 {
                splat(plane.point(graph.coordinate(at: a)), plane.point(graph.coordinate(at: b)))
            } else {
                buffer.removeAll(keepingCapacity: true)
                graph.appendGeometry(ofEdge: edgeID, forward: true, skipFirst: false, to: &buffer)
                var previous = plane.point(buffer[0])
                for vertex in buffer.dropFirst() {
                    let next = plane.point(vertex)
                    splat(previous, next)
                    previous = next
                }
            }
        }
    }

    /// Where the raster of a component lies and how many cells it has; `nil` for a component without nodes.
    private static func extent(graph: RoutingGraph, strong: StrongComponents, component: Int32, radius: Double,
                               cellMeters: Double) -> (plane: LocalPlane, minX: Double, minY: Double, columns: Int, rows: Int)? {
        let ids = strong.idPointer
        // Node bounding box of the component.
        var minLat = Double.infinity, maxLat = -Double.infinity, minLon = Double.infinity, maxLon = -Double.infinity
        var any = false
        for node in 0..<graph.nodeCount where ids[node] == component {
            let p = graph.coordinate(at: node)
            minLat = min(minLat, p.latitude); maxLat = max(maxLat, p.latitude)
            minLon = min(minLon, p.longitude); maxLon = max(maxLon, p.longitude)
            any = true
        }
        guard any else { return nil }
        let plane = LocalPlane(origin: GeoPoint(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2))
        let low = plane.point(GeoPoint(latitude: minLat, longitude: minLon))
        let high = plane.point(GeoPoint(latitude: maxLat, longitude: maxLon))
        let minX = low.x - radius, minY = low.y - radius
        return (plane, minX, minY, Int(((high.x + radius) - minX) / cellMeters) + 1,
                Int(((high.y + radius) - minY) / cellMeters) + 1)
    }

    /// Raster bytes per cell: distance and direction.
    static let rasterBytesPerCell = 2
    /// Working bytes per cell of `FieldPlacer.minima`: four `Double` maps of the cost at once (the bands, the joined
    /// grid and the two passes of the window minimum).
    static let searchBytesPerCell = 32

    /// The memory a search over these components needs at most, computed before anything is built: the rasters of all of
    /// them plus the cost maps of the largest (components and scales are searched one after another).
    static func estimatedSearchBytes(graph: RoutingGraph, strong: StrongComponents, components: [Int32], radius: Double,
                                     cellMeters: Double) -> Int {
        var total = 0, largest = 0
        for component in components {
            guard let extent = extent(graph: graph, strong: strong, component: component, radius: radius,
                                      cellMeters: cellMeters) else { continue }
            let cells = extent.columns * extent.rows
            total += cells
            largest = max(largest, cells)
        }
        return rasterBytesPerCell * total + searchBytesPerCell * largest
    }

    deinit {
        distance.deallocate()
        direction.deallocate()
    }

    private func splat(_ a: ShapePoint, _ b: ShapePoint) {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return }
        var angle = atan2(dy, dx)
        if angle < 0 { angle += .pi }
        if angle >= .pi { angle -= .pi }
        let code = UInt8(min(255, Int(angle / .pi * 256)))
        let firstColumn = max(0, Int((min(a.x, b.x) - radius - minX) / cellMeters))
        let lastColumn = min(columns - 1, Int((max(a.x, b.x) + radius - minX) / cellMeters))
        let firstRow = max(0, Int((min(a.y, b.y) - radius - minY) / cellMeters))
        let lastRow = min(rows - 1, Int((max(a.y, b.y) + radius - minY) / cellMeters))
        guard firstColumn <= lastColumn, firstRow <= lastRow else { return }
        for row in firstRow...lastRow {
            let cy = minY + (Double(row) + 0.5) * cellMeters
            for column in firstColumn...lastColumn {
                let cx = minX + (Double(column) + 0.5) * cellMeters
                let t = min(max(((cx - a.x) * dx + (cy - a.y) * dy) / lengthSquared, 0), 1)
                let px = a.x + t * dx - cx, py = a.y + t * dy - cy
                let d = (px * px + py * py).squareRoot()
                if d > radius { continue }
                let q = UInt8(min(254, Int((d / distanceStep).rounded())))
                let index = row * columns + column
                if q < distance[index] {
                    distance[index] = q
                    direction[index] = code
                }
            }
        }
    }
}

/// Lazily built, cached distance fields of one province (one per profile,
/// component and radius class: component numbers belong to a profile).
/// Thread-safe; a field is built once, concurrent callers wait.
public final class DistanceFieldCache: @unchecked Sendable {
    struct Key: Hashable { let profile: RoutingProfile.Kind; let component: Int32; let radius: Double; let cell: Double }

    private let lock = NSLock()
    private var fields: [Key: DistanceField?] = [:]

    public init() {}

    func field(graph: RoutingGraph, strong: StrongComponents, component: Int32, radius: Double,
               cellMeters: Double) -> DistanceField? {
        let key = Key(profile: strong.profile.kind, component: component, radius: radius, cell: cellMeters)
        lock.lock()
        defer { lock.unlock() }
        if let cached = fields[key] { return cached }
        let built = DistanceField(graph: graph, strong: strong, component: component, radius: radius, cellMeters: cellMeters)
        fields[key] = .some(built)
        return built
    }

    /// Forgets every raster of another profile, radius or cell size (a search in progress keeps its own references).
    func discard(keeping profile: RoutingProfile.Kind, radius: Double, cellMeters: Double) {
        lock.lock()
        defer { lock.unlock() }
        fields = fields.filter { $0.key.profile == profile && $0.key.radius == radius && $0.key.cell == cellMeters }
    }

    /// Total raster bytes currently cached.
    public var allocatedBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return fields.values.reduce(0) { $0 + ($1?.allocatedBytes ?? 0) }
    }

    public var fieldCount: Int { lock.lock(); defer { lock.unlock() }; return fields.count }
}
