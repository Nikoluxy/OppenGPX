import CoreGraphics
import Foundation

/// What the map draws for the road network at one camera: a province raster (100 m/px and coarser), the ready raster tiles (5 up to
/// 100 m/px, with the vector map as the placeholder for the tiles still rendering), or the vector cells of the plan (below 5 m/px).
/// The drawing code and the coverage measurement both use this, so they cannot disagree about what is on screen.
public struct MapRoadLayer: Sendable {
    public let raster: RoadFarRaster?
    /// The ready tiles of the view (empty outside the tile zoom range).
    public let tiles: [RoadTile]
    /// Map-plane rectangles of the view's tiles that are not rendered yet; the vector map shows there (clipped to these rectangles).
    public let pendingTileRects: [CGRect]
    /// True when the camera is in the tile zoom range (5 up to 100 m/px) and no province raster applies.
    public let usesTiles: Bool
    public let plan: RoadViewPlan

    public init(raster: RoadFarRaster?, tiles: [RoadTile] = [], pendingTileRects: [CGRect] = [], usesTiles: Bool = false, plan: RoadViewPlan) {
        self.raster = raster
        self.tiles = tiles
        self.pendingTileRects = pendingTileRects
        self.usesTiles = usesTiles
        self.plan = plan
    }

    /// `displayScale` is the display's backing scale (it selects the resolution of the tiles that are looked up, see `RoadTiles.plan`).
    public static func make(scene: ProvinceMapScene, camera: MapCamera, size: CGSize, displayScale: Double = 1) -> MapRoadLayer {
        let mpp = Double(camera.metersPerPixel)
        let visible = camera.visibleBounds(in: size)
        if let raster = scene.farRaster(forMetersPerPixel: mpp) {
            return MapRoadLayer(raster: raster, plan: scene.index.plan(visible: visible, metersPerPixel: camera.metersPerPixel))
        }
        if let tilePlan = RoadTiles.plan(visible: visible, metersPerPixel: mpp, displayScale: displayScale) {
            var ready: [RoadTile] = [], pending: [CGRect] = []
            let keys = tilePlan.keys
            for key in keys {
                // A tile of another resolution (the window just moved to a display with another scale) is drawn until the new one is rendered.
                if let tile = scene.tiles.tile(for: key) ?? scene.tiles.tileAtAnyScale(key) { ready.append(tile) } else { pending.append(RoadTiles.rect(of: key)) }
            }
            // With every tile of the view ready the vector plan is not needed at all.
            let plan = pending.isEmpty && !ready.isEmpty ? RoadViewPlan(draws: [], shownTiers: [], drawnEdgeCount: 0, candidateEdgeCount: 0)
                : scene.index.plan(visible: visible, metersPerPixel: camera.metersPerPixel)
            return MapRoadLayer(raster: nil, tiles: ready, pendingTileRects: pending, usesTiles: !keys.isEmpty, plan: plan)
        }
        // Neither a province raster nor tiles: the vector map. Below 5 m/px it draws everything; beyond it (a window too large for tiles, or the first
        // moments of a province before its rasters exist) it is the only map there is, so the coverage fill keeps areas with only minor roads from being empty.
        return MapRoadLayer(raster: nil, plan: scene.index.plan(visible: visible, metersPerPixel: camera.metersPerPixel, fill: mpp >= RoadTiles.minimumMetersPerPixel))
    }

    /// The cells that are stroked as vectors: all of the plan, or nothing when a province raster draws the network or every tile of the
    /// view is ready (the plan is empty then).
    public var vectorDraws: [RoadCellDraw] {
        raster == nil ? plan.draws : []
    }
}

/// The dense city cores the coverage measurement and the screenshots look at (the bounding-box centre and corners of a province are rural
/// or at sea and never see a city street grid). Centres are approximate district centres; the views are 773x418 pt at `zooms`.
public enum DenseCoreViews {
    public struct Core: Sendable {
        public let name: String
        public let provinceCode: String
        public let latitude: Double
        public let longitude: Double
    }

    public static let istanbulAnkara: [Core] = [
        Core(name: "Fatih", provinceCode: "TR-34", latitude: 41.0186, longitude: 28.9397),
        Core(name: "Kadikoy", provinceCode: "TR-34", latitude: 40.9910, longitude: 29.0290),
        Core(name: "Sisli", provinceCode: "TR-34", latitude: 41.0600, longitude: 28.9870),
        Core(name: "Bagcilar", provinceCode: "TR-34", latitude: 41.0390, longitude: 28.8570),
        Core(name: "Kizilay", provinceCode: "TR-06", latitude: 39.9208, longitude: 32.8541),
    ]
    /// A small province's town centre, so the quick test suite also asserts on a dense core.
    public static let kirklareli = Core(name: "Kirklareli", provinceCode: "TR-39", latitude: 41.7350, longitude: 27.2250)

    public static let zooms: [Double] = [6, 8, 12, 19, 25, 40, 59, 75]
    /// Below the first tile level (5 m/px) the map is vector (every tier, unthinned): its zooms are asserted like the tiles'.
    public static let vectorZooms: [Double] = [2, 4]
}

/// A view split into `cells` x `cells` squares; a square is "covered" when a road passes through it.
public struct ViewCoverage: Equatable, Sendable {
    public let cells: Int
    public private(set) var flags: [Bool]

    public init(cells: Int) {
        self.cells = cells
        flags = [Bool](repeating: false, count: cells * cells)
    }

    public var coveredCount: Int { flags.lazy.filter { $0 }.count }

    /// Marks the squares a view-space segment passes through (clipped to the view).
    public mutating func mark(from a: CGPoint, to b: CGPoint, in size: CGSize) {
        // Clip the parameter range to the view (slab method).
        var t0 = 0.0, t1 = 1.0
        let dx = Double(b.x - a.x), dy = Double(b.y - a.y)
        for (p, q) in [(-dx, Double(a.x)), (dx, Double(size.width - a.x)), (-dy, Double(a.y)), (dy, Double(size.height - a.y))] {
            if p == 0 { if q < 0 { return } } else {
                let r = q / p
                if p < 0 { if r > t1 { return }; t0 = max(t0, r) } else { if r < t0 { return }; t1 = min(t1, r) }
            }
        }
        let cellWidth = Double(size.width) / Double(cells), cellHeight = Double(size.height) / Double(cells)
        let length = (dx * dx + dy * dy).squareRoot() * (t1 - t0)
        let steps = max(1, Int((length / (min(cellWidth, cellHeight) / 2)).rounded(.up)))
        for step in 0...steps {
            let t = t0 + (t1 - t0) * Double(step) / Double(steps)
            markPoint(x: Double(a.x) + dx * t, y: Double(a.y) + dy * t, cellWidth: cellWidth, cellHeight: cellHeight)
        }
    }

    public mutating func set(row: Int, column: Int) {
        flags[row * cells + column] = true
    }

    public mutating func mark(point: CGPoint, in size: CGSize) {
        markPoint(x: Double(point.x), y: Double(point.y), cellWidth: Double(size.width) / Double(cells), cellHeight: Double(size.height) / Double(cells))
    }

    private mutating func markPoint(x: Double, y: Double, cellWidth: Double, cellHeight: Double) {
        let column = min(max(Int(x / cellWidth), 0), cells - 1), row = min(max(Int(y / cellHeight), 0), cells - 1)
        flags[row * cells + column] = true
    }

    /// Squares covered in `reference` but not in `self`.
    public func missing(comparedTo reference: ViewCoverage) -> [Int] {
        flags.indices.filter { reference.flags[$0] && !flags[$0] }
    }
}

/// Every road feature of a province projected once (the display geometry of every edge and every display-layer polyline), to compute the
/// reference coverage of any view by brute force (no level of detail, no thinning, no raster, no index).
public struct ReferenceEdges: Sendable {
    let points: [CGPoint]
    let offsets: [Int32]
    let tiers: [UInt8]

    public init(graph: RoutingGraph, plane: MapPlane) {
        var points: [CGPoint] = []
        var offsets: [Int32] = [0]
        var tiers: [UInt8] = []
        var geometry: [GeoPoint] = []
        let display = graph.displayReader
        for edge in 0..<graph.edgeCount {
            tiers.append(UInt8(RoadTier(graph.edge(at: edge).highwayClass).rawValue))
            geometry.removeAll(keepingCapacity: true)
            if let display, display.hasEdgeLines {
                display.appendEdge(edge, forward: true, skipFirst: false, to: &geometry)
            } else {
                graph.appendGeometry(ofEdge: edge, forward: true, skipFirst: false, to: &geometry)
            }
            for point in geometry { points.append(plane.point(point)) }
            offsets.append(Int32(points.count))
        }
        for line in 0..<(display?.layerCount ?? 0) {
            tiers.append(UInt8(RoadTier(display?.layerHighwayClass(at: line) ?? .unknown).rawValue))
            geometry.removeAll(keepingCapacity: true)
            display?.appendLayer(line, to: &geometry)
            for point in geometry { points.append(plane.point(point)) }
            offsets.append(Int32(points.count))
        }
        self.points = points
        self.offsets = offsets
        self.tiers = tiers
    }

    public var edgeCount: Int { offsets.count - 1 }

    /// The squares of the view the edges of `tiers` (all tiers by default) pass through.
    public func coverage(camera: MapCamera, size: CGSize, cells: Int = 16, tiers wanted: Set<RoadTier> = Set(RoadTier.allCases)) -> ViewCoverage {
        var result = ViewCoverage(cells: cells)
        let visible = camera.visibleBounds(in: size)
        for edge in 0..<edgeCount where wanted.contains(RoadTier(rawValue: Int(tiers[edge])) ?? .path) {
            let start = Int(offsets[edge]), end = Int(offsets[edge + 1])
            var previous = points[start]
            for index in (start + 1)..<end {
                let current = points[index]
                if min(previous.x, current.x) <= visible.maxX, max(previous.x, current.x) >= visible.minX,
                   min(previous.y, current.y) <= visible.maxY, max(previous.y, current.y) >= visible.minY {
                    result.mark(from: camera.viewPoint(previous, in: size), to: camera.viewPoint(current, in: size), in: size)
                }
                previous = current
            }
        }
        return result
    }
}

public enum RoadCoverage {
    /// The squares of the view the map actually draws roads in: vector polylines of the plan (where no ready tile covers the view), the pixels
    /// of the province raster and the pixels of the ready tiles.
    public static func drawn(layer: MapRoadLayer, scene: ProvinceMapScene, camera: MapCamera, size: CGSize, cells: Int = 16) -> ViewCoverage {
        var vector = ViewCoverage(cells: cells)
        for draw in layer.vectorDraws {
            let set = scene.index.polylines(for: draw)
            for polyline in 0..<set.polylineCount {
                let start = Int(set.offsets[polyline]), end = Int(set.offsets[polyline + 1])
                guard end - start >= 2 else { continue }
                for index in (start + 1)..<end {
                    vector.mark(from: camera.viewPoint(set.points[index - 1], in: size), to: camera.viewPoint(set.points[index], in: size), in: size)
                }
            }
        }
        var result = ViewCoverage(cells: cells)
        if layer.usesTiles {
            // The vector placeholder only counts where a tile is still missing (the app clips it to those tiles); a square counts when its
            // middle lies in one of them.
            let pending = layer.pendingTileRects
            for row in 0..<cells { for column in 0..<cells where vector.flags[row * cells + column] {
                let middle = camera.mapPoint(CGPoint(x: (Double(column) + 0.5) * Double(size.width) / Double(cells),
                                                      y: (Double(row) + 0.5) * Double(size.height) / Double(cells)), in: size)
                if pending.contains(where: { $0.contains(middle) }) { result.set(row: row, column: column) }
            } }
        } else {
            result = vector
        }
        if let raster = layer.raster { markMask(raster.image, bounds: raster.bounds, metersPerPixel: raster.pixelMeters, camera: camera, size: size, into: &result) }
        for tile in layer.tiles {
            markMask(tile.image, bounds: tile.rect, metersPerPixel: tile.pixelMeters, camera: camera, size: size, into: &result)
        }
        return result
    }

    /// Marks the squares that contain at least one ink pixel of an 8-bit alpha mask (alpha >= `RoadFarRaster.inkThreshold`; only the pixels
    /// inside the view are read). `bounds` is the map-plane rectangle of the image's top-left pixel corner onwards, `metersPerPixel` its pixel size.
    static func markMask(_ image: CGImage, bounds: CGRect, metersPerPixel level: Double, camera: MapCamera, size: CGSize, into result: inout ViewCoverage) {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return }
        let visible = camera.visibleBounds(in: size).intersection(bounds)
        guard !visible.isNull else { return }
        let x0 = max(Int((Double(visible.minX) - Double(bounds.minX)) / level), 0)
        let x1 = min(Int((Double(visible.maxX) - Double(bounds.minX)) / level), image.width - 1)
        let y0 = max(Int((Double(visible.minY) - Double(bounds.minY)) / level), 0)
        let y1 = min(Int((Double(visible.maxY) - Double(bounds.minY)) / level), image.height - 1)
        guard x0 <= x1, y0 <= y1 else { return }
        let rowBytes = image.bytesPerRow
        for y in y0...y1 {
            for x in x0...x1 where bytes[y * rowBytes + x] >= RoadFarRaster.inkThreshold {
                let plane = CGPoint(x: Double(bounds.minX) + (Double(x) + 0.5) * level, y: Double(bounds.minY) + (Double(y) + 0.5) * level)
                result.mark(point: camera.viewPoint(plane, in: size), in: size)
            }
        }
    }
}
