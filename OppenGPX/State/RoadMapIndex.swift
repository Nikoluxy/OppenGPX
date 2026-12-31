import CoreGraphics
import Foundation

/// Road classes grouped into four visibility tiers for the level of detail of the map.
public enum RoadTier: Int, CaseIterable, Sendable {
    case major = 0        // motorway, trunk, primary
    case secondary = 1    // secondary, tertiary
    case minor = 2        // residential, unclassified, living street, road
    case path = 3         // service, tracks, footways, paths, cycleways, steps, ...

    public init(_ highway: OGPXFormat.HighwayClass) {
        switch highway {
        case .motorway, .trunk, .primary: self = .major
        case .secondary, .tertiary: self = .secondary
        case .residential, .unclassified, .road, .livingStreet: self = .minor
        default: self = .path
        }
    }
}

/// A grid cell of one of the two grids: coarse (12 km, tiers major and secondary) or fine (1.5 km, all four tiers).
public struct RoadCellID: Hashable, Sendable {
    public let coarse: Bool
    public let column: Int32
    public let row: Int32
}

/// Projected polylines of one cell and tier, in map-plane metres: `points[offsets[i] ..< offsets[i + 1]]` is polyline i.
public struct RoadPolylineSet: Sendable {
    public let points: [CGPoint]
    public let offsets: [Int32]
    public var polylineCount: Int { max(offsets.count - 1, 0) }
}

/// One cell to draw in the current view: which tier, with which stride (draw every n-th edge of the cell).
public struct RoadCellDraw: Hashable, Sendable {
    public let cell: RoadCellID
    public let tier: RoadTier
    public let stride: Int
    public let edgeCount: Int
    /// Douglas-Peucker tolerance in metres (a power of two; 0 = full geometry): far zoom does not need every vertex.
    public let tolerance: Float
    /// A coverage fill: edges of a tier that is not shown at this zoom, drawn in a fine cell that has too few shown edges,
    /// so that no area with roads is left empty (see `RoadMapIndex.fillTarget`).
    public var isFill = false
}

/// The visible part of the road network for one camera: cells to draw, grouped tier by tier (major first).
public struct RoadViewPlan: Sendable {
    public let draws: [RoadCellDraw]
    public let shownTiers: [RoadTier]
    /// Edges that will actually be drawn (after striding).
    public let drawnEdgeCount: Int
    /// Edges of the shown tiers in the visible cells (before striding).
    public let candidateEdgeCount: Int
}

/// Spatial index over the road features of a province for the schematic map. A **feature** is one drawn polyline: the display geometry (3 m) of
/// a routing edge (feature ids `0 ..< edgeCount`, the edge's own id) or a polyline of the pack's display layer (ids from `edgeCount` on:
/// motorway/trunk, access-rejected roads, dropped components, border remnants; none of them is routed on). Built once per province (off the main
/// thread): every feature goes into each grid cell its bounding box touches, per tier. Drawing asks for the cells in
/// view; the projected polylines of a cell and tier are computed on first use and cached, so panning and zooming
/// never re-project geometry that was already shown.
public final class RoadMapIndex: @unchecked Sendable {
    public static let coarseCellMeters = 12_000.0
    public static let fineCellMeters = 1_500.0
    /// One drawn edge per this many square pixels of a fine cell is the density the coverage fill aims for.
    public static let fillPixelsPerEdge = 40.0
    /// Feature budget per tier and frame beyond the vector range (the placeholder for tiles that are not rendered yet): beyond it every
    /// n-th feature is drawn (a thinned network).
    public static let edgeBudget: [Int] = [20_000, 20_000, 20_000, 12_000]
    /// Safety net of the vector range (below `RoadTiles.minimumMetersPerPixel`), where the map is drawn unthinned: no measured view
    /// comes near it (measured: at most 46,000 edges in a dense core at 5 m/px, in all tiers together), a view that large is thinned instead of stalling.
    public static let vectorSafetyBudget = 100_000

    public let plane: MapPlane
    public let graph: RoutingGraph
    /// Reads the display lines of the edges and the display layer without a lock (nil for a pack without display sections: the edges' routing
    /// geometry is drawn then).
    private let display: DisplayGeometryReader?
    /// Number of features: the routing edges and the display layer's polylines.
    public let featureCount: Int
    private let edgeCount: Int
    private let minX: Double
    private let minY: Double
    private let grids: [Grid]               // [coarse, fine]

    private struct Grid {
        let cellMeters: Double
        let columns: Int
        let rows: Int
        /// Per tier: `starts` (cells + 1 prefix sums) and the edge ids, cell by cell.
        var starts: [[UInt32]]
        var ids: [[UInt32]]
    }

    private let lock = NSLock()
    private var cache: [CacheKey: RoadPolylineSet] = [:]
    private static let cacheLimit = 6_000

    private struct CacheKey: Hashable {
        let cell: RoadCellID
        let tier: RoadTier
        let stride: Int
        let tolerance: Float
    }

    /// Builds the index (one pass over all edges' geometry; about 45 ms for Istanbul's 515,312 edges on an Apple M4):
    /// call it off the main thread (`MapSceneStore` does).
    public init(graph: RoutingGraph, plane: MapPlane) {
        self.graph = graph
        self.plane = plane
        let bounds = graph.bounds
        let corners = [GeoPoint(latitude: bounds.minLatitude, longitude: bounds.minLongitude),
                       GeoPoint(latitude: bounds.maxLatitude, longitude: bounds.maxLongitude)].map(plane.point)
        let planeBounds = MapPlane.bounds(of: corners).insetBy(dx: -200, dy: -200)
        minX = Double(planeBounds.minX)
        minY = Double(planeBounds.minY)

        // Pass 1: bounding box and tier of every feature.
        let edgeCount = graph.edgeCount
        self.edgeCount = edgeCount
        let display = graph.displayReader
        self.display = display
        let layerCount = display?.layerCount ?? 0
        let featureCount = edgeCount + layerCount
        self.featureCount = featureCount
        var boxes = [Float](repeating: 0, count: featureCount * 4)
        var tiers = [UInt8](repeating: 0, count: featureCount)
        var geometry: [GeoPoint] = []
        for id in 0..<featureCount {
            geometry.removeAll(keepingCapacity: true)
            Self.appendGeometry(feature: id, graph: graph, display: display, edgeCount: edgeCount, to: &geometry)
            var lowX = Double.infinity, highX = -Double.infinity, lowY = Double.infinity, highY = -Double.infinity
            for point in geometry {
                let p = plane.point(point)
                lowX = min(lowX, Double(p.x)); highX = max(highX, Double(p.x))
                lowY = min(lowY, Double(p.y)); highY = max(highY, Double(p.y))
            }
            boxes[id * 4] = Float(lowX - planeBounds.minX); boxes[id * 4 + 1] = Float(lowY - planeBounds.minY)
            boxes[id * 4 + 2] = Float(highX - planeBounds.minX); boxes[id * 4 + 3] = Float(highY - planeBounds.minY)
            tiers[id] = UInt8(RoadTier(id < edgeCount ? graph.edge(at: id).highwayClass : (display?.layerHighwayClass(at: id - edgeCount) ?? .unknown)).rawValue)
        }

        // Pass 2: counting sort into the two grids.
        func buildGrid(cellMeters: Double, tierRange: ClosedRange<Int>) -> Grid {
            let columns = max(1, Int(ceil(Double(planeBounds.width) / cellMeters)))
            let rows = max(1, Int(ceil(Double(planeBounds.height) / cellMeters)))
            let cells = columns * rows
            var starts = [[UInt32]](repeating: [UInt32](repeating: 0, count: cells + 1), count: RoadTier.allCases.count)
            var ids = [[UInt32]](repeating: [], count: RoadTier.allCases.count)
            func cellRange(_ id: Int) -> (Int, Int, Int, Int) {
                let c0 = min(max(Int(Double(boxes[id * 4]) / cellMeters), 0), columns - 1)
                let r0 = min(max(Int(Double(boxes[id * 4 + 1]) / cellMeters), 0), rows - 1)
                let c1 = min(max(Int(Double(boxes[id * 4 + 2]) / cellMeters), 0), columns - 1)
                let r1 = min(max(Int(Double(boxes[id * 4 + 3]) / cellMeters), 0), rows - 1)
                return (c0, c1, r0, r1)
            }
            for id in 0..<featureCount where tierRange.contains(Int(tiers[id])) {
                let (c0, c1, r0, r1) = cellRange(id)
                let tier = Int(tiers[id])
                for row in r0...r1 { for column in c0...c1 { starts[tier][row * columns + column + 1] += 1 } }
            }
            for tier in tierRange {
                for cell in 0..<cells { starts[tier][cell + 1] += starts[tier][cell] }
                ids[tier] = [UInt32](repeating: 0, count: Int(starts[tier][cells]))
            }
            var fill = starts
            for id in 0..<featureCount where tierRange.contains(Int(tiers[id])) {
                let (c0, c1, r0, r1) = cellRange(id)
                let tier = Int(tiers[id])
                for row in r0...r1 {
                    for column in c0...c1 {
                        let cell = row * columns + column
                        ids[tier][Int(fill[tier][cell])] = UInt32(id)
                        fill[tier][cell] += 1
                    }
                }
            }
            return Grid(cellMeters: cellMeters, columns: columns, rows: rows, starts: starts, ids: ids)
        }
        // The coarse grid serves drawing the top tiers in few strokes; the fine grid holds every tier (the coverage fill and the
        // per-cell counts need all of them).
        grids = [buildGrid(cellMeters: Self.coarseCellMeters, tierRange: 0...1),
                 buildGrid(cellMeters: Self.fineCellMeters, tierRange: 0...3)]
    }

    // MARK: Level of detail

    /// The tiers the **placeholder** map shows at `metersPerPixel` (5 m/px and coarser, where raster tiles draw the map and the vector map
    /// only fills the tiles that are not rendered yet): major and secondary roads when zoomed far out (major = motorway, trunk and primary:
    /// the display layer holds the motorways and trunks, which the routing graphs do not), residential streets from 20 m/px down, everything
    /// below 6 m/px. In the vector range (below `RoadTiles.minimumMetersPerPixel`) every tier is drawn.
    public static func shownTiers(metersPerPixel: CGFloat) -> [RoadTier] {
        switch metersPerPixel {
        case 20...: return [.major, .secondary]
        case 6..<20: return [.major, .secondary, .minor]
        default: return RoadTier.allCases
        }
    }

    /// How many edges a fine cell should show at `metersPerPixel`: one per `fillPixelsPerEdge` square pixels of the cell, at
    /// least two. Far out a cell is a few pixels wide, so every cell with roads shows its best one or two edges; zoomed in the
    /// target exceeds what any cell holds.
    public static func fillTarget(metersPerPixel: CGFloat) -> Int {
        let side = fineCellMeters / Double(metersPerPixel)
        return max(2, Int((side * side / fillPixelsPerEdge).rounded(.up)))
    }

    /// Vertices closer than about half a pixel to the simplified line are dropped; quantised to powers of two so the
    /// cache is shared across nearby zoom levels. Below 6 m/px the full geometry is used (so always in the vector range).
    public static func simplificationTolerance(metersPerPixel: CGFloat) -> Float {
        guard metersPerPixel >= 6 else { return 0 }
        return Float(pow(2, floor(log2(Double(metersPerPixel) * 0.5))))
    }

    /// The cells and strides to draw for the map-plane rectangle `visible` at `metersPerPixel`.
    /// Below `RoadTiles.minimumMetersPerPixel` (the vector range) every tier is drawn with the full geometry and nothing is thinned (up to
    /// `vectorSafetyBudget` per tier); from there on this is the placeholder for tiles that are still rendering (tiers by zoom, thinned to
    /// `budget`, simplified).
    /// `tiers` overrides the tiers shown at this zoom (the far-zoom raster uses fewer tiers at its coarse levels).
    /// `fill: true` adds the coverage fill of the tiers that are not shown (only the province rasters at 50 m/px and coarser need it: they
    /// stroke a reduced network, and a region with only lower-tier roads must not be left empty); the vector range and the placeholder never do.
    public func plan(visible: CGRect, metersPerPixel: CGFloat, budget givenBudget: [Int]? = nil,
                     tiers shown: [RoadTier]? = nil, fill: Bool = false) -> RoadViewPlan {
        let isVector = Double(metersPerPixel) < RoadTiles.minimumMetersPerPixel
        let budget = givenBudget ?? (isVector ? [Int](repeating: Self.vectorSafetyBudget, count: RoadTier.allCases.count) : Self.edgeBudget)
        var draws: [RoadCellDraw] = []
        var drawn = 0, candidates = 0
        let tiers = shown ?? (isVector ? RoadTier.allCases : Self.shownTiers(metersPerPixel: metersPerPixel))
        let tolerance = isVector ? 0 : Self.simplificationTolerance(metersPerPixel: metersPerPixel)
        var strides = [Int](repeating: 1, count: RoadTier.allCases.count)
        for tier in tiers {
            let gridIndex = tier.rawValue <= 1 ? 0 : 1
            let grid = grids[gridIndex]
            let range = cellRange(of: visible, in: grid)
            var cells: [(RoadCellID, Int)] = []
            var total = 0
            for row in range.rows { for column in range.columns {
                let index = row * grid.columns + column
                let count = Int(grid.starts[tier.rawValue][index + 1] - grid.starts[tier.rawValue][index])
                if count > 0 {
                    cells.append((RoadCellID(coarse: gridIndex == 0, column: Int32(column), row: Int32(row)), count))
                    total += count
                }
            } }
            candidates += total
            var stride = 1
            while total / stride > budget[tier.rawValue] { stride *= 2 }
            strides[tier.rawValue] = stride
            for (cell, count) in cells {
                draws.append(RoadCellDraw(cell: cell, tier: tier, stride: stride, edgeCount: count, tolerance: tolerance))
                drawn += (count + stride - 1) / stride
            }
        }

        // Coverage fill: a fine cell that shows fewer edges than the target gets edges of the tiers that are not shown (best tier
        // first), evenly spaced in the cell's edge order, up to the target. Cells with enough shown edges get nothing, so the
        // fill is a few thousand edges at most (view area / fillPixelsPerEdge).
        let hidden = RoadTier.allCases.filter { !tiers.contains($0) }
        var filled = 0
        if fill, !hidden.isEmpty {
            let fine = grids[1]
            let target = Self.fillTarget(metersPerPixel: metersPerPixel)
            let range = cellRange(of: visible, in: fine)
            for row in range.rows { for column in range.columns {
                let index = row * fine.columns + column
                var present = 0
                for tier in tiers {
                    let count = Int(fine.starts[tier.rawValue][index + 1] - fine.starts[tier.rawValue][index])
                    present += (count + strides[tier.rawValue] - 1) / strides[tier.rawValue]
                }
                var need = target - present
                for tier in hidden where need > 0 {
                    let count = Int(fine.starts[tier.rawValue][index + 1] - fine.starts[tier.rawValue][index])
                    guard count > 0 else { continue }
                    let stride = max(1, (count + need - 1) / need)
                    draws.append(RoadCellDraw(cell: RoadCellID(coarse: false, column: Int32(column), row: Int32(row)), tier: tier,
                                              stride: stride, edgeCount: count, tolerance: tolerance, isFill: true))
                    let drawnHere = (count + stride - 1) / stride
                    filled += drawnHere
                    need -= drawnHere
                }
            } }
        }
        return RoadViewPlan(draws: draws, shownTiers: tiers, drawnEdgeCount: drawn + filled, candidateEdgeCount: candidates)
    }

    private func cellRange(of rect: CGRect, in grid: Grid) -> (columns: ClosedRange<Int>, rows: ClosedRange<Int>) {
        let c0 = min(max(Int(floor((Double(rect.minX) - minX) / grid.cellMeters)), 0), grid.columns - 1)
        let c1 = min(max(Int(floor((Double(rect.maxX) - minX) / grid.cellMeters)), 0), grid.columns - 1)
        let r0 = min(max(Int(floor((Double(rect.minY) - minY) / grid.cellMeters)), 0), grid.rows - 1)
        let r1 = min(max(Int(floor((Double(rect.maxY) - minY) / grid.cellMeters)), 0), grid.rows - 1)
        return (c0...max(c0, c1), r0...max(r0, r1))
    }

    // MARK: Geometry

    /// Feature ids of a cell and tier (all of them, unstrided), for tests.
    public func edgeIDs(cell: RoadCellID, tier: RoadTier) -> [Int] {
        let grid = grids[cell.coarse ? 0 : 1]
        let index = Int(cell.row) * grid.columns + Int(cell.column)
        guard index >= 0, index < grid.columns * grid.rows, !grid.ids[tier.rawValue].isEmpty else { return [] }
        return grid.ids[tier.rawValue][Int(grid.starts[tier.rawValue][index])..<Int(grid.starts[tier.rawValue][index + 1])].map(Int.init)
    }

    /// The map-plane rectangle of a cell.
    public func bounds(of cell: RoadCellID) -> CGRect {
        let size = cell.coarse ? Self.coarseCellMeters : Self.fineCellMeters
        return CGRect(x: minX + Double(cell.column) * size, y: minY + Double(cell.row) * size, width: size, height: size)
    }

    /// Projected polylines of a cell, tier and stride; computed once, then served from the cache. `useCache: false` computes without
    /// reading or filling the cache (the far-zoom raster render touches thousands of cells once and must not evict what the map on
    /// screen is using).
    public func polylines(for draw: RoadCellDraw, useCache: Bool = true) -> RoadPolylineSet {
        let key = CacheKey(cell: draw.cell, tier: draw.tier, stride: draw.stride, tolerance: draw.tolerance)
        if useCache {
            lock.lock()
            if let cached = cache[key] {
                lock.unlock()
                return cached
            }
            lock.unlock()
        }
        let ids = edgeIDs(cell: draw.cell, tier: draw.tier)
        var points: [CGPoint] = []
        var offsets: [Int32] = [0]
        var geometry: [GeoPoint] = []
        var position = 0
        while position < ids.count {
            geometry.removeAll(keepingCapacity: true)
            Self.appendGeometry(feature: ids[position], graph: graph, display: display, edgeCount: edgeCount, to: &geometry)
            let projected = geometry.map(plane.point)
            points.append(contentsOf: draw.tolerance > 0 ? Self.simplified(projected, tolerance: Double(draw.tolerance)) : projected)
            offsets.append(Int32(points.count))
            position += draw.stride
        }
        let built = RoadPolylineSet(points: points, offsets: offsets)
        guard useCache else { return built }
        lock.lock()
        if cache.count >= Self.cacheLimit { cache.removeAll(keepingCapacity: true) }
        cache[key] = built
        lock.unlock()
        return built
    }

    /// The ids of the features of `tier` whose grid cells touch `rect` (a superset of the features that intersect it), each once, ascending. Used by the
    /// raster tiles: unlike `plan` it reads the fine grid for every tier and never thins.
    public func edgeIDs(touching rect: CGRect, tier: RoadTier) -> [UInt32] {
        let fine = grids[1]
        let range = cellRange(of: rect, in: fine)
        var ids: [UInt32] = []
        for row in range.rows { for column in range.columns {
            let index = row * fine.columns + column
            ids.append(contentsOf: fine.ids[tier.rawValue][Int(fine.starts[tier.rawValue][index])..<Int(fine.starts[tier.rawValue][index + 1])])
        } }
        ids.sort()
        var unique: [UInt32] = []
        unique.reserveCapacity(ids.count)
        for id in ids where unique.last != id { unique.append(id) }
        return unique
    }

    /// Appends the projected geometry of one feature (map-plane metres, simplified to `tolerance` when it is above 0) to `points`;
    /// `scratch` is a reusable buffer. Returns the number of points appended.
    @discardableResult
    public func appendProjected(feature id: Int, tolerance: Float, to points: inout [CGPoint], scratch: inout [GeoPoint]) -> Int {
        scratch.removeAll(keepingCapacity: true)
        Self.appendGeometry(feature: id, graph: graph, display: display, edgeCount: edgeCount, to: &scratch)
        let before = points.count
        if tolerance > 0 {
            points.append(contentsOf: Self.simplified(scratch.map(plane.point), tolerance: Double(tolerance)))
        } else {
            for point in scratch { points.append(plane.point(point)) }
        }
        return points.count - before
    }

    /// The geometry of a feature in the map's terms: the display line of an edge, or all vertices of a display-layer polyline.
    private static func appendGeometry(feature id: Int, graph: RoutingGraph, display: DisplayGeometryReader?, edgeCount: Int, to points: inout [GeoPoint]) {
        if id < edgeCount {
            if let display, display.hasEdgeLines {
                display.appendEdge(id, forward: true, skipFirst: false, to: &points)
            } else {
                graph.appendGeometry(ofEdge: id, forward: true, skipFirst: false, to: &points)
            }
        } else {
            display?.appendLayer(id - edgeCount, to: &points)
        }
    }

    /// All vertices of a feature (the display line of an edge, or a display-layer polyline), unprojected (tests and tools).
    public func geometry(ofFeature id: Int) -> [GeoPoint] {
        var points: [GeoPoint] = []
        Self.appendGeometry(feature: id, graph: graph, display: display, edgeCount: edgeCount, to: &points)
        return points
    }

    /// The feature behind an id: the routing edge's id, or the display-layer polyline's group (tests and tools).
    public func layerGroup(ofFeature id: Int) -> DisplayLayerGroup? {
        id >= edgeCount ? display?.layerGroup(at: id - edgeCount) : nil
    }

    /// The edge count per tier of every non-empty fine (1.5 km) cell, with the cell's map-plane rectangle (tests and the coverage tools).
    public func fineCellCounts() -> [(cell: RoadCellID, rect: CGRect, perTier: [Int])] {
        let fine = grids[1]
        var result: [(RoadCellID, CGRect, [Int])] = []
        for row in 0..<fine.rows { for column in 0..<fine.columns {
            let index = row * fine.columns + column
            let counts = RoadTier.allCases.map { Int(fine.starts[$0.rawValue][index + 1] - fine.starts[$0.rawValue][index]) }
            guard counts.contains(where: { $0 > 0 }) else { continue }
            let cell = RoadCellID(coarse: false, column: Int32(column), row: Int32(row))
            result.append((cell, bounds(of: cell), counts))
        } }
        return result
    }

    /// Douglas-Peucker simplification (endpoints kept).
    static func simplified(_ points: [CGPoint], tolerance: Double) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let (first, last) = stack.popLast() {
            guard last - first > 1 else { continue }
            let a = points[first], b = points[last]
            let dx = Double(b.x - a.x), dy = Double(b.y - a.y)
            let length = (dx * dx + dy * dy).squareRoot()
            var farthest = 0.0, index = first
            for i in (first + 1)..<last {
                let px = Double(points[i].x - a.x), py = Double(points[i].y - a.y)
                let distance = length > 0 ? abs(px * dy - py * dx) / length : (px * px + py * py).squareRoot()
                if distance > farthest { farthest = distance; index = i }
            }
            if farthest > tolerance {
                keep[index] = true
                stack.append((first, index))
                stack.append((index, last))
            }
        }
        return zip(points, keep).filter(\.1).map(\.0)
    }

    public var cachedSetCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }
}
