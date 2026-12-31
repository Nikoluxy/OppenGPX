import Foundation

/// One placement of the scaled shape: a centre and a scale variation.
struct PlacementCandidate: Sendable, Equatable {
    let index: Int
    let center: GeoPoint
    let scale: Double
}

/// How candidate placements are generated.
public enum PlacementMethod: String, Sendable, Equatable {
    /// Adaptive 1–3 km lattice, scored by nearest-road queries, then local refinement.
    case lattice
    /// Exhaustive ~50 m search on a per-component distance field.
    case distanceField
}

/// Parameters of the adaptive candidate grid.
public struct PlacementConfig: Sendable, Equatable {
    public var method: PlacementMethod = .lattice
    /// Distance-field resolution and the radius classes (the smallest class that
    /// covers the snap radius is used, so fields are shared between shapes).
    public var fieldCellMeters = 50.0
    public var fieldRadiusClasses: [Double] = [150, 300, 600]
    /// Exact-query refinement of the best field candidates starts at this step
    /// (0 = none); the field is only 50 m accurate.
    public var fieldRefineMeters = 50.0
    /// Lattice spacing in dense areas.
    public var baseStepMeters = 1_000.0
    /// Scale variations (the shape is never rotated).
    public var scales: [Double] = [0.9, 1.0, 1.1]
    /// The base step grows (×`stepGrowth`, at most `maxStepGrowths` times) until
    /// the candidate count is at most this.
    public var maximumCandidates = 6_000
    public var stepGrowth = 1.2
    public var maxStepGrowths = 16
    /// Density = average nodes per graph grid cell in the 3×3 neighbourhood of
    /// the lattice point. Dense keeps every lattice point (1 km), medium every
    /// second one (2 km), sparse every third one (3 km).
    public var densePerCell = 25.0
    public var mediumPerCell = 8.0
    public var mediumStepFactor = 2
    public var sparseStepFactor = 3
    /// A candidate is skipped when a coarse sample point lies where the 3×3
    /// neighbourhood holds fewer nodes than this (low-density area).
    public var lowDensityMinNodes = 3
    /// Samples checked for density and containment: every `coarseStride`-th.
    public var coarseStride = 8
    /// Safety margin to the province outline and raster resolution.
    public var boundaryMarginMeters = 50.0
    public var boundaryCellMeters = 50.0

    public init() {}
}

/// Node counts per graph grid cell and their 3×3 neighbourhood sums.
struct DensityMap: Sendable {
    let graph: RoutingGraph
    let rows: Int
    let columns: Int
    /// 3×3 neighbourhood node count per cell.
    let neighbourhood: [Int32]

    init(graph: RoutingGraph) {
        self.graph = graph
        rows = graph.header.gridRows
        columns = graph.header.gridColumns
        var counts = [Int32](repeating: 0, count: rows * columns)
        for cell in 0..<(rows * columns) { counts[cell] = Int32(graph.nodeRange(inCell: cell).count) }
        var sums = [Int32](repeating: 0, count: rows * columns)
        for row in 0..<rows {
            for column in 0..<columns {
                var total: Int32 = 0
                for r in max(0, row - 1)...min(rows - 1, row + 1) {
                    for c in max(0, column - 1)...min(columns - 1, column + 1) { total += counts[r * columns + c] }
                }
                sums[row * columns + column] = total
            }
        }
        neighbourhood = sums
    }

    /// Nodes in the 3×3 cell neighbourhood around `point`.
    func nodes(around point: GeoPoint) -> Int {
        let (row, column) = graph.gridCell(containing: point)
        return Int(neighbourhood[row * columns + column])
    }
}

/// Candidate generation: lattice → density thinning → fit / containment / density filters.
enum ShapePlacer {
    /// Shape sample points (metres, centred) scaled by `scale`.
    @inline(__always)
    static func placed(_ shapeMeters: [ShapePoint], center: GeoPoint, scale: Double, plane: LocalPlane? = nil) -> [GeoPoint] {
        let plane = plane ?? LocalPlane(origin: center)
        return shapeMeters.map { plane.geo(ShapePoint(x: $0.x * scale, y: $0.y * scale)) }
    }

    /// Half extents (metres) of the shape's bounding box.
    static func halfExtents(_ shapeMeters: [ShapePoint]) -> (x: Double, y: Double) {
        let xs = shapeMeters.map { abs($0.x) }, ys = shapeMeters.map { abs($0.y) }
        return (xs.max() ?? 0, ys.max() ?? 0)
    }

    /// Generates candidates; returns the base step actually used.
    static func generate(
        shapeMeters: [ShapePoint],
        graph: RoutingGraph,
        density: DensityMap,
        mask: SafeMask?,
        config: PlacementConfig
    ) -> (candidates: [PlacementCandidate], baseStepMeters: Double) {
        var step = config.baseStepMeters
        var result: [PlacementCandidate] = []
        for _ in 0...config.maxStepGrowths {
            result = lattice(shapeMeters: shapeMeters, graph: graph, density: density, mask: mask, config: config, step: step)
            if result.count <= config.maximumCandidates { break }
            step *= config.stepGrowth
        }
        return (result, step)
    }

    private static func lattice(
        shapeMeters: [ShapePoint],
        graph: RoutingGraph,
        density: DensityMap,
        mask: SafeMask?,
        config: PlacementConfig,
        step: Double
    ) -> [PlacementCandidate] {
        let bounds = graph.bounds
        let centerLatitude = (bounds.minLatitude + bounds.maxLatitude) / 2
        let stepLatitude = step / LocalPlane.metersPerDegreeLatitude
        let stepLongitude = step / (LocalPlane.metersPerDegreeLatitude * cos(centerLatitude * .pi / 180))
        let half = halfExtents(shapeMeters)
        let maxScale = config.scales.max() ?? 1
        let marginLatitude = half.y * maxScale / LocalPlane.metersPerDegreeLatitude
        let marginLongitude = half.x * maxScale / (LocalPlane.metersPerDegreeLatitude * cos(centerLatitude * .pi / 180))
        let coarseIndices = Array(stride(from: 0, to: shapeMeters.count, by: max(1, config.coarseStride)))
            + [shapeMeters.count - 1]

        var candidates: [PlacementCandidate] = []
        var row = 0
        while true {
            let latitude = bounds.minLatitude + marginLatitude + Double(row) * stepLatitude
            if latitude > bounds.maxLatitude - marginLatitude { break }
            var column = 0
            while true {
                let longitude = bounds.minLongitude + marginLongitude + Double(column) * stepLongitude
                if longitude > bounds.maxLongitude - marginLongitude { break }
                defer { column += 1 }
                let center = GeoPoint(latitude: latitude, longitude: longitude)

                // Density thinning of the lattice (1 km dense, 2 km medium, 3 km sparse).
                let perCell = Double(density.nodes(around: center)) / 9.0
                let factor = perCell >= config.densePerCell ? 1 : (perCell >= config.mediumPerCell ? config.mediumStepFactor
                                                                                                    : config.sparseStepFactor)
                if row % factor != 0 || column % factor != 0 { continue }

                let plane = LocalPlane(origin: center)
                for scale in config.scales {
                    var acceptable = true
                    // Coarse samples: low-density areas.
                    for index in coarseIndices {
                        let p = plane.geo(ShapePoint(x: shapeMeters[index].x * scale, y: shapeMeters[index].y * scale))
                        if density.nodes(around: p) < config.lowDensityMinNodes { acceptable = false; break }
                    }
                    guard acceptable else { continue }
                    // Containment with safety margin: every sample point.
                    if let mask {
                        for point in shapeMeters {
                            let p = plane.geo(ShapePoint(x: point.x * scale, y: point.y * scale))
                            if !mask.isSafe(p) { acceptable = false; break }
                        }
                    }
                    guard acceptable else { continue }
                    candidates.append(PlacementCandidate(index: candidates.count, center: center, scale: scale))
                }
            }
            row += 1
        }
        return candidates
    }
}
