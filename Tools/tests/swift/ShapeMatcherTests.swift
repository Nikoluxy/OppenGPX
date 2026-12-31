import Foundation

// Shape matcher tests: placement, alignment, routing helpers, scoring, the
// matcher end to end (self-check loops, edge cases, determinism, cancellation).
// Uses `expect` / `fail` from main.swift and helpers from RoutingTests.swift.

private func pt(_ x: Double, _ y: Double) -> ShapePoint { ShapePoint(x: x, y: y) }
private func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool { abs(a - b) <= tolerance }

private func match(_ shape: NormalizedShape, _ province: ShapeMatchProvince, _ profile: RoutingProfile, km: Double,
                   mode: SizeMode = .routeLength, config: ShapeMatchConfig = ShapeMatchConfig()) async throws -> ShapeMatchOutcome {
    try await ShapeMatcher(config: config).match(shape: shape, province: province, profile: profile,
                                                 size: try ShapeSizing(mode: mode, targetKm: km))
}

/// Structural checks every outcome must satisfy.
private func validate(_ outcome: ShapeMatchOutcome, province: ShapeMatchProvince, profile: RoutingProfile,
                      polygon: ProvincePolygon?, label: String, km: Double = 5, config: ShapeMatchConfig = ShapeMatchConfig()) {
    let router = Router(graph: province.graph)
    let strong = province.graph.strongComponents(for: profile)
    switch outcome.status {
    case let .found(count):
        expect(count == outcome.routes.count && count >= 1 && count <= config.resultLimit, "\(label): status count \(count) vs \(outcome.routes.count)")
    default:
        expect(outcome.routes.isEmpty, "\(label): non-found status must have no routes")
    }
    // The order is the score less the length penalty (drawings); a result of a retry may come from the uncorrected
    // search, which orders by the score alone.
    let penalised = outcome.routes.map {
        $0.score - config.length.rankingPenalty(ratio: province.graph.displayLengthMeters(of: $0.route) / (km * 1_000))
    }
    let scores = outcome.routes.map(\.score)
    func descends(_ values: [Double]) -> Bool { zip(values, values.dropFirst()).allSatisfy { $0 >= $1 } }
    expect(descends(penalised) || (outcome.diagnostics.retries > 0 && descends(scores)), "\(label): result order \(scores) / \(penalised)")
    for (index, result) in outcome.routes.enumerated() {
        expect(result.rank == index + 1, "\(label): rank order")
        expect(result.score >= config.minimumScore && result.score <= 100, "\(label): score range \(result.score)")
        expect(result.score == result.components.score, "\(label): score equals components.score")
        let c = result.components
        expect(c.meanDeviationMeters >= 0 && c.meanDeviationMeters <= c.hausdorffMeters + 1e-9, "\(label): mean deviation \(c.meanDeviationMeters) m must not exceed Hausdorff \(c.hausdorffMeters) m")
        let route = result.route
        expect(route.nodes.count == route.edges.count + 1, "\(label): node/edge count")
        expect(router.pathCost(route.edges, profile: profile) != nil, "\(label): edges must be connected and traversable")
        var length = 0.0
        for edge in route.edges { length += province.graph.edgeLength(at: edge.edgeID) }
        expect(near(length, route.lengthMeters, 1e-6 * max(1, length)), "\(label): route length")
        for node in route.nodes {
            expect(strong.componentID(ofNode: node) == result.componentID, "\(label): route leaves its component")
        }
        if let polygon {
            for point in route.points { expect(polygon.contains(point) || polygon.boundaryDistanceMeters(point) < 6, "\(label): route point outside province") }
        }
        expect(result.placedShape.count == 96, "\(label): placed shape sample count")
        // A first-pass route has a lattice scale; a second-pass one that scale times the clamped length factor.
        if let pass = config.length.secondPass {
            expect(result.placement.scale >= 0.9 * pass.minimumFactor - 1e-9 && result.placement.scale <= 1.1 * pass.maximumFactor + 1e-9,
                   "\(label): scale variation")
        } else {
            expect([0.9, 1.0, 1.1].contains(result.placement.scale), "\(label): scale variation")
        }
        for first in 0..<index {
            let a = Set(outcome.routes[first].route.edges.map(\.edgeID)), b = Set(route.edges.map(\.edgeID))
            var shared = 0.0, la = 0.0, lb = 0.0
            for e in a { la += province.graph.edgeLength(at: e); if b.contains(e) { shared += province.graph.edgeLength(at: e) } }
            for e in b { lb += province.graph.edgeLength(at: e) }
            expect(shared / max(min(la, lb), 1) < config.duplicateOverlap, "\(label): results \(first + 1) and \(index + 1) are near-duplicates")
        }
    }
}

/// A real loop from the graph: A -> B -> C -> A through the main component.
private func realLoop(graph: RoutingGraph, profile: RoutingProfile, rng: inout SplitMix64) -> Route? {
    let router = Router(graph: graph)
    let strong = graph.strongComponents(for: profile)
    for _ in 0..<400 {
        var a = randomNode(graph: graph, component: nil, rng: &rng)
        var tries = 0
        while strong.componentID(ofNode: a) != 0 && tries < 200 { a = randomNode(graph: graph, component: nil, rng: &rng); tries += 1 }
        guard strong.componentID(ofNode: a) == 0 else { continue }
        let pa = graph.coordinate(at: a)
        func nearbyNode(_ from: GeoPoint, _ distance: Double, _ bearing: Double) -> Int? {
            let target = GeoPoint(latitude: from.latitude + distance * cos(bearing) / 111_195,
                                  longitude: from.longitude + distance * sin(bearing) / (111_195 * cos(from.latitude * .pi / 180)))
            return graph.nearestNode(to: target, strongComponents: strong, componentID: 0, maxDistanceMeters: 300)?.nodeID
        }
        let bearing = Double.random(in: 0..<(2 * .pi), using: &rng)
        guard let b = nearbyNode(pa, 1_100, bearing), let c = nearbyNode(pa, 1_100, bearing + .pi / 3) else { continue }
        guard let loop = router.routeThrough(waypoints: [a, b, c, a], profile: profile) else { continue }
        // A real, fat loop: enough length and enclosed area, no heavy retracing.
        let plane = LocalPlane(origin: pa)
        let pts = loop.points.map(plane.point)
        var area = 0.0
        for i in 0..<(pts.count - 1) { area += pts[i].x * pts[i + 1].y - pts[i + 1].x * pts[i].y }
        area = abs(area) / 2
        let uniqueEdges = Set(loop.edges.map(\.edgeID)).count
        if loop.lengthMeters >= 2_500, loop.lengthMeters <= 8_000, area / (loop.lengthMeters * loop.lengthMeters) >= 0.035,
           Double(uniqueEdges) >= 0.9 * Double(loop.edges.count) { return loop }
    }
    return nil
}

private func canvasStrokes(from points: [GeoPoint]) -> [[ShapePoint]] {
    let plane = LocalPlane(origin: points[0])
    let planar = points.map(plane.point)
    let minX = planar.map(\.x).min()!, maxX = planar.map(\.x).max()!
    let minY = planar.map(\.y).min()!, maxY = planar.map(\.y).max()!
    let side = max(maxX - minX, maxY - minY)
    return [planar.map { pt(($0.x - minX) / side, (maxY - $0.y) / side) }]     // canvas: y down
}

func runShapeMatcherTests(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry], quick: Bool = false) async throws {
    print("--- Shape matcher ---")
    try testPlanarGeometry()
    try testPackBoundary(store: store, provinces: provinces, quick: quick)
    try await testBoundaryMask(store: store, provinces: provinces)
    let graph39 = try store.loadGraph(for: "TR-39")
    let province39 = ShapeMatchProvince(graph: graph39)          // outline from the pack, no external data
    let polygon39 = try controlPolygon(for: graph39)
    try testRoutingHelpers(graph: graph39)
    try await testPlacement(province: province39)
    try await testMatcherBasics(province: province39, polygon: polygon39, quick: quick)
    try await testBoundaryStates(store: store, province39: province39)
    try await testEdgeCases(store: store, provinces: provinces, province39: province39, quick: quick)
    try await testDistanceField(store: store, provinces: provinces, province39: province39, quick: quick)
    try await testSelfCheck(store: store, provinces: provinces, quick: quick)
    try await testLengthControl(province: province39, quick: quick)
    if !quick {
        try await testSecondPass(province39: province39)
        try await testRetries(store: store, province39: province39)
    }
    print("PASS shape matcher: all tests")
}

// MARK: - Geometry

private func testPlanarGeometry() throws {
    let plane = LocalPlane(origin: GeoPoint(latitude: 41.0, longitude: 28.0))
    for (dx, dy) in [(0.0, 0.0), (1_000.0, 0.0), (0.0, -2_500.0), (12_345.0, 6_789.0)] {
        let round = plane.point(plane.geo(pt(dx, dy)))
        expect(near(round.x, dx, 1e-6) && near(round.y, dy, 1e-6), "LocalPlane round trip")
    }
    let a = plane.geo(pt(0, 0)), b = plane.geo(pt(3_000, 4_000))
    expect(near(GeoMath.haversineMeters(a, b), 5_000, 5), "LocalPlane distance ≈ haversine (\(GeoMath.haversineMeters(a, b)))")

    let line = (0...10).map { pt(Double($0) * 100, 0) }
    let shifted = line.map { pt($0.x, $0.y + 30) }
    expect(near(PlanarGeometry.discreteFrechet(line, shifted), 30), "Fréchet of parallel lines")
    expect(near(PlanarGeometry.hausdorff(line, shifted), 30), "Hausdorff of parallel lines")
    expect(PlanarGeometry.discreteFrechet(line, line) == 0, "Fréchet identical = 0")
    // Fréchet respects order: a curve and its reverse are far apart, Hausdorff cannot see it.
    expect(near(PlanarGeometry.discreteFrechet(line, Array(line.reversed())), 1_000), "Fréchet sees reversed direction")
    expect(PlanarGeometry.hausdorff(line, Array(line.reversed())) == 0, "Hausdorff ignores direction")
    // Hausdorff: one outlier dominates.
    let spike = line.enumerated().map { $0.offset == 5 ? pt(500, 200) : $0.element }
    expect(near(PlanarGeometry.hausdorff(line, spike), 200), "Hausdorff outlier")
    expect(PlanarGeometry.discreteFrechet(line, spike) >= 200, "Fréchet outlier")
    expect(near(PlanarGeometry.discreteFrechet([pt(0, 0)], [pt(3, 4)]), 5), "Fréchet single points")
    // Mean distance (the "mean deviation" of a result): known geometry.
    let samples = ShapeNormalizer.resample(shifted, count: 101)   // equal spacing along the line
    expect(near(PlanarGeometry.meanDistance(from: samples, to: line), 30), "mean distance of a line 30 m beside the other is 30")
    expect(PlanarGeometry.meanDistance(from: line, to: line) == 0, "mean distance of identical lines is 0")
    // Half of the samples on the line, half 40 m off it: mean 20, Hausdorff (directed) 40, so mean <= Hausdorff and strictly smaller.
    let half = (0...99).map { pt(Double($0) * 10, $0 < 50 ? 0 : 40) }
    expect(near(PlanarGeometry.meanDistance(from: half, to: line), 20), "mean distance half on, half 40 m off the line is 20")
    expect(PlanarGeometry.meanDistance(from: half, to: line) < PlanarGeometry.directedHausdorff(from: half, to: line), "mean is below the maximum for an uneven fit")
    // The mean is an average over arc length: a single 200 m outlier among 11 vertices moves it by far less than the maximum.
    let spiked = ShapeNormalizer.resample(spike, count: 201)
    let spikeMean = PlanarGeometry.meanDistance(from: spiked, to: line)
    expect(spikeMean > 0 && spikeMean < 60 && spikeMean <= PlanarGeometry.directedHausdorff(from: spiked, to: line), "mean of an outlier curve (\(spikeMean))")
    // Point-to-segment (not point-to-vertex): the midpoint of a long segment is 0 m from it, though 500 m from both vertices.
    expect(near(PlanarGeometry.meanDistance(from: [pt(500, 0)], to: [pt(0, 0), pt(1_000, 0)]), 0), "distance to the segment, not to its vertices")
    // Two-way mean: a route that skips half of the shape must show a clearly higher mean than one that follows all of it, although every
    // sample of the short route lies close to the shape (the one-way mean route -> shape cannot see the skipped half).
    let shapeLine = ShapeNormalizer.resample(line, count: 128)
    let following = ShapeNormalizer.resample(shifted, count: 128)                                             // all of it, 30 m beside
    let skipping = ShapeNormalizer.resample([pt(0, 30), pt(500, 30)], count: 128)                            // the first half only, 30 m beside
    let followMean = PlanarGeometry.twoWayMeanDistance(shapeLine, following)
    let skipMean = PlanarGeometry.twoWayMeanDistance(shapeLine, skipping)
    expect(near(followMean, 30, 0.5), "two-way mean of a route that follows the whole shape 30 m beside it is about 30 (\(followMean))")
    expect(near(PlanarGeometry.meanDistance(from: skipping, to: shapeLine), 30, 0.5), "the one-way mean cannot see the skipped half (30 m)")
    expect(skipMean > 2 * followMean, "a route that skips half of the shape has a clearly higher two-way mean (\(skipMean) vs \(followMean))")
    expect(near(PlanarGeometry.twoWayMeanDistance(shapeLine, following), PlanarGeometry.twoWayMeanDistance(following, shapeLine)), "the two-way mean is symmetric")
    expect(PlanarGeometry.twoWayMeanDistance(line, line) == 0, "two-way mean of identical lines is 0")
    for (a, b) in [(shapeLine, following), (shapeLine, skipping), (shapeLine, spiked), (half, shapeLine)] {
        expect(PlanarGeometry.twoWayMeanDistance(a, b) <= PlanarGeometry.hausdorff(a, b) + 1e-9, "two-way mean <= Hausdorff")
    }
    print("PASS geometry: local plane, discrete Fréchet, Hausdorff, mean distance (known values), two-way mean (skipped half)")
}

private func testBoundaryMask(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry]) async throws {
    let graph = try store.loadGraph(for: "TR-39")
    let boundary = ProvinceBoundary(polygons: try graph.readBoundary()!.control)
    let mask = boundary.safeMask(cellMeters: 50, marginMeters: 50)
    expect(boundary.safeMask(cellMeters: 50, marginMeters: 50) === mask, "safe mask cached")
    let polygon = try controlPolygon(for: graph)
    var rng = SplitMix64(seed: 404)
    var checked = 0, safe = 0
    let b = boundary.bounds
    for _ in 0..<4_000 {
        let p = GeoPoint(latitude: Double.random(in: b.minLatitude...b.maxLatitude, using: &rng),
                         longitude: Double.random(in: b.minLongitude...b.maxLongitude, using: &rng))
        let inside = polygon.contains(p)
        let margin = inside ? polygon.boundaryDistanceMeters(p) : 0
        if mask.isSafe(p) {
            safe += 1
            expect(inside && margin >= 40, "safe cell must be inside with margin (margin \(margin))")   // cell size slack
        } else if inside && margin > 130 {
            fail("point inside with margin \(margin) m must be safe")
        }
        checked += 1
    }
    expect(safe > 500 && checked == 4_000, "mask covers the province (\(safe) safe of \(checked))")
    // ProvinceBoundary.contains agrees with the test-side polygon.
    for _ in 0..<500 {
        let p = GeoPoint(latitude: Double.random(in: b.minLatitude...b.maxLatitude, using: &rng),
                         longitude: Double.random(in: b.minLongitude...b.maxLongitude, using: &rng))
        expect(boundary.contains(p) == polygon.contains(p), "ProvinceBoundary.contains")
    }
    print("PASS province boundary (from the pack): safe mask (inside + margin) agrees with exact polygon tests")
}

// MARK: - Routing helpers

private func testRoutingHelpers(graph: RoutingGraph) throws {
    // Waypoints: both ends, connector ends, bounded count.
    let single = try ShapeTemplate.circle.normalizedShape()
    let (indices, mandatory) = ShapeRouter.waypointIndices(shape: single, totalLengthMeters: 5_000, config: ShapeRoutingConfig())
    expect(indices.first == 0 && indices.last == 95 && indices == indices.sorted() && Set(indices).count == indices.count, "waypoints sorted unique with both ends")
    expect(indices.count >= 12 && indices.count <= 48 && mandatory.filter { $0 }.count == 2, "waypoint count / mandatory ends")
    let two = try ShapeNormalizer.normalize(strokes: [[pt(0.1, 0.2), pt(0.9, 0.2), pt(0.5, 0.2)], [pt(0.1, 0.8), pt(0.9, 0.8), pt(0.5, 0.8)]])
    let jump = two.jumpSegments[0]
    let (twoIndices, _) = ShapeRouter.waypointIndices(shape: two, totalLengthMeters: 3_000, config: ShapeRoutingConfig())
    expect(twoIndices.contains(jump) && twoIndices.contains(jump + 1), "connector ends are waypoints")
    expect(ShapeRouter.waypointIndices(shape: single, totalLengthMeters: 100_000, config: ShapeRoutingConfig()).indices.count <= 49, "waypoint cap")

    // Spur detection on synthetic edge sequences made from real adjacent edges.
    var chain: [RouteEdge] = []
    for start in 0..<graph.nodeCount where chain.count < 3 {
        var node = start
        var visited: Set<Int> = [start]
        chain = []
        while chain.count < 3 {
            let (first, count) = graph.nodeAdjacency(node)
            var advanced = false
            for index in first..<(first + count) {
                let edgeID = graph.adjacencyEdge(index), other = graph.adjacencyOther(index)
                if !visited.contains(other), graph.edgeNodeA(edgeID) != graph.edgeNodeB(edgeID) {
                    chain.append(RouteEdge(edgeID: edgeID, forward: graph.edgeNodeA(edgeID) == node))
                    visited.insert(other); node = other; advanced = true; break
                }
            }
            if !advanced { break }
        }
    }
    expect(chain.count == 3, "built a 3-edge chain")
    func back(_ e: RouteEdge) -> RouteEdge { RouteEdge(edgeID: e.edgeID, forward: !e.forward) }
    let out = Array(chain.prefix(1)) + [back(chain[0])]                         // depth-1 spur
    let spurs1 = ShapeRouter.detectSpurs(edges: out, graph: graph)
    expect(spurs1.count == 1 && spurs1[0].depth == 1 && spurs1[0].tipNodeIndex == 1, "depth-1 spur")
    expect(near(spurs1[0].lengthMeters, 2 * graph.edgeLength(at: chain[0].edgeID), 1e-9), "spur length = out + back")
    let deep = chain + chain.reversed().map(back)                                // depth-3 spur
    let spurs3 = ShapeRouter.detectSpurs(edges: deep, graph: graph)
    expect(spurs3.count == 1 && spurs3[0].depth == 3 && spurs3[0].tipNodeIndex == 3, "depth-3 spur")
    expect(ShapeRouter.detectSpurs(edges: chain, graph: graph).isEmpty, "straight chain has no spur")
    let embedded = [chain[0], chain[1], back(chain[1])]                          // spur after a longer approach
    expect(ShapeRouter.detectSpurs(edges: embedded, graph: graph) == [SpurRun(tipNodeIndex: 2, depth: 1, lengthMeters: 2 * graph.edgeLength(at: chain[1].edgeID))], "spur after an approach")
    let zigzag = [chain[0], chain[1], back(chain[1]), chain[1]]                  // out, back, out again: two reversals
    expect(ShapeRouter.detectSpurs(edges: zigzag, graph: graph).count == 2, "two reversals are two spurs")
    let uturns = ShapeRouter.countUTurns(edges: deep, graph: graph, profile: .foot)
    expect(uturns == 1, "one reversal in the spur (got \(uturns))")
    expect(ShapeRouter.countUTurns(edges: [], graph: graph, profile: .foot) == 0, "no edges, no U-turns")
    print("PASS routing helpers: waypoint selection, spur detection, U-turn counting")
}

// MARK: - Placement

private func testPlacement(province: ShapeMatchProvince) async throws {
    let graph = province.graph
    let shape = try ShapeTemplate.heart.normalizedShape()
    let sizing = try ShapeSizing(targetKm: 5)
    let meters = shape.scaledPoints(sizing: sizing)
    let density = DensityMap(graph: graph)
    let config = PlacementConfig()
    let mask = province.boundary!.safeMask(cellMeters: config.boundaryCellMeters, marginMeters: config.boundaryMarginMeters)
    let (candidates, step) = ShapePlacer.generate(shapeMeters: meters, graph: graph, density: density, mask: mask, config: config)
    expect(!candidates.isEmpty && candidates.count <= config.maximumCandidates, "candidate count \(candidates.count)")
    expect(step >= config.baseStepMeters, "base step only grows")
    expect(candidates.enumerated().allSatisfy { $0.offset == $0.element.index }, "candidate indices sequential")
    expect(Set(candidates.map(\.scale)) == Set(config.scales), "all scale variations present")
    let polygon = try controlPolygon(for: graph)
    for candidate in candidates.prefix(400) {
        let plane = LocalPlane(origin: candidate.center)
        for p in meters {
            let g = plane.geo(pt(p.x * candidate.scale, p.y * candidate.scale))
            expect(polygon.contains(g) && polygon.boundaryDistanceMeters(g) >= 40, "candidate sample outside the safe area")
        }
    }
    // Deterministic.
    let again = ShapePlacer.generate(shapeMeters: meters, graph: graph, density: density, mask: mask, config: config)
    expect(again.candidates == candidates, "placement is deterministic")
    // Tight cap grows the step.
    var capped = config
    capped.maximumCandidates = max(50, candidates.count / 6)
    let fewer = ShapePlacer.generate(shapeMeters: meters, graph: graph, density: density, mask: mask, config: capped)
    expect(fewer.candidates.count <= capped.maximumCandidates && fewer.baseStepMeters > step, "step grows to meet the candidate cap")
    // Density thinning (no mask, no cap): all-dense keeps every 1 km lattice point, all-sparse every 3rd row/column.
    var dense = config
    dense.densePerCell = 0; dense.maximumCandidates = 10_000_000
    var thin = config
    thin.densePerCell = 1e9; thin.mediumPerCell = 1e9; thin.maximumCandidates = 10_000_000
    let denseCount = ShapePlacer.generate(shapeMeters: meters, graph: graph, density: density, mask: nil, config: dense).candidates.count
    let thinCount = ShapePlacer.generate(shapeMeters: meters, graph: graph, density: density, mask: nil, config: thin).candidates.count
    expect(thinCount * 6 < denseCount && thinCount * 12 > denseCount, "sparse thinning keeps ~1/9 (\(thinCount) vs \(denseCount))")
    // Low-density filter removes everything when the threshold is absurd.
    var empty = config
    empty.lowDensityMinNodes = 1_000_000
    expect(ShapePlacer.generate(shapeMeters: meters, graph: graph, density: density, mask: nil, config: empty).candidates.isEmpty,
           "low-density filter")
    print("PASS placement: \(candidates.count) candidates at \(Int(step)) m, all inside the safe area; thinning, cap and low-density filter work")
}

// MARK: - Matcher basics

private func testMatcherBasics(province: ShapeMatchProvince, polygon: ProvincePolygon, quick: Bool = false) async throws {
    let heart = try ShapeTemplate.heart.normalizedShape()
    let outcome = try await match(heart, province, .foot, km: 5)
    validate(outcome, province: province, profile: .foot, polygon: polygon, label: "TR-39 heart")
    guard case .found = outcome.status else { fail("TR-39 heart should be found: \(outcome.status.summary)") }
    let d = outcome.diagnostics
    expect(d.candidateCount > 0 && d.alignedCount <= d.candidateCount && d.finalistCount <= 50 && d.routedCount <= d.finalistCount, "diagnostics counts")
    expect(d.timings.totalSeconds >= d.timings.alignmentSeconds + d.timings.routingSeconds, "timings add up")
    print(String(format: "PASS TR-39 heart foot: %@; best %.1f; %d candidates -> %d aligned -> %d finalists -> %d routed in %.2f s",
                 outcome.status.summary, outcome.routes[0].score, d.candidateCount, d.alignedCount, d.finalistCount, d.routedCount, d.timings.totalSeconds))

    // Determinism: repeated runs and different worker counts give identical output.
    func fingerprint(_ o: ShapeMatchOutcome) -> [String] {
        o.routes.map { "\($0.score)|\($0.route.edges.map(\.edgeID))|\($0.placement.center.latitude),\($0.placement.center.longitude),\($0.placement.scale)" }
    }
    let second = try await match(heart, province, .foot, km: 5)
    expect(fingerprint(second) == fingerprint(outcome), "same input, same output")
    // The single-worker run is slow, so it is in the full suite only.
    let workerCounts = quick ? [3] : [1, 3]
    for workers in workerCounts {
        var config = ShapeMatchConfig()
        config.workerCount = workers
        let other = try await match(heart, province, .foot, km: 5, config: config)
        expect(fingerprint(other) == fingerprint(outcome), "worker count \(workers) must not change the result")
    }
    print("PASS determinism: repeated runs and \((workerCounts + [ShapeMatchConfig().workerCount]).map(String.init).joined(separator: "/")) workers give identical results")

    // Progress: monotone, 0 -> 100, phases in order.
    let collector = ProgressCollector()
    let withProgress = try await ShapeMatcher().match(shape: heart, province: province, profile: .foot,
                                                      size: try ShapeSizing(), progress: { collector.add($0) })
    let events = collector.events
    expect(fingerprint(withProgress) == fingerprint(outcome), "progress callback does not change results")
    expect(events.first?.percent == 0 && events.last?.percent == 100, "progress runs 0...100")
    expect(zip(events, events.dropFirst()).allSatisfy { $0.fraction <= $1.fraction }, "progress is monotone")
    let phases = events.map(\.phase)
    expect(phases.first == .preparing && phases.last == .selecting && phases.contains(.aligning) && phases.contains(.routing), "progress phases")
    print("PASS progress: \(events.count) callbacks, 0 → 100%, phases \(Set(phases.map(\.rawValue)).sorted())")

    // Cancellation.
    let task = Task { try await match(heart, province, .foot, km: 5) }
    task.cancel()
    do { _ = try await task.value; fail("cancelled match must throw") }
    catch is CancellationError {}
    print("PASS cancellation: a cancelled Task throws CancellationError")

    // Both profiles.
    let bike = try await match(heart, province, .bicycle, km: 5)
    validate(bike, province: province, profile: .bicycle, polygon: polygon, label: "TR-39 heart bicycle")
    expect(!bike.routes.isEmpty, "bicycle heart found: \(bike.status.summary)")
    print(String(format: "PASS bicycle: %@, best %.1f", bike.status.summary, bike.routes[0].score))

    // Score components reported separately and consistent.
    let c = outcome.routes[0].components
    let weights = ShapeScoreConfig()
    var weighted = weights.frechetWeight * c.frechetScore + weights.hausdorffWeight * c.hausdorffScore
        + weights.lengthWeight * c.lengthScore + weights.spurWeight * c.spurScore
    var total = weights.frechetWeight + weights.hausdorffWeight + weights.lengthWeight + weights.spurWeight
    if let closure = c.closureScore { weighted += weights.closureWeight * closure; total += weights.closureWeight }
    expect(near(c.score, 100 * weighted / total, 1e-9), "score is the documented weighted mean of the components")
    expect(c.closureScore != nil && c.connectorScore == nil, "closed single stroke: closure yes, connector no")
    // Independent recomputation of the mean deviation for a single stroke (no connectors): two-way mean of the route samples and the placed shape samples.
    for result in outcome.routes {
        let plane = LocalPlane(origin: result.placement.center)
        let shapePlane = result.placedShape.map(plane.point), routePlane = result.route.points.map(plane.point)
        let samples = ShapeNormalizer.resample(routePlane, count: ShapeScoreConfig().comparisonSamples)
        let shapeSamples = ShapeNormalizer.resample(shapePlane, count: ShapeScoreConfig().comparisonSamples)
        let mean = (PlanarGeometry.meanDistance(from: samples, to: shapeSamples) + PlanarGeometry.meanDistance(from: shapeSamples, to: samples)) / 2
        expect(mean > 0 && near(mean, result.components.meanDeviationMeters, 0.05 * max(mean, 1)),
               "rank \(result.rank): mean deviation \(result.components.meanDeviationMeters) m equals the independent recomputation \(mean) m")
        expect(result.components.meanDeviationMeters < result.components.hausdorffMeters, "rank \(result.rank): the mean is below the maximum deviation for a real route")
    }
    print("PASS score components: reported separately; score = weighted mean")
}

/// Lets a progress callback cancel the task that reports it.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    private var requested = false
    func set(_ action: @escaping @Sendable () -> Void) {
        lock.lock(); self.action = action; let now = requested; lock.unlock()
        if now { action() }
    }
    func cancel() {
        lock.lock(); requested = true; let action = self.action; lock.unlock()
        action?()
    }
}

private final class ProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ShapeMatchProgress] = []
    func add(_ event: ShapeMatchProgress) { lock.lock(); storage.append(event); lock.unlock() }
    var events: [ShapeMatchProgress] { lock.lock(); defer { lock.unlock() }; return storage }
}

// MARK: - Requested route length and retries (drawings)

private func routeLines(_ o: ShapeMatchOutcome) -> [String] {
    o.routes.map { "\($0.score)|\($0.route.edges.map(\.edgeID))|\($0.placement.center.latitude),\($0.placement.scale)" }
}

private func testLengthControl(province: ShapeMatchProvince, quick: Bool) async throws {
    let plain = ShapeMatchConfig()
    var expected = LengthControlConfig()
    expected.footDetourFactor = 1.30
    expected.bicycleDetourFactor = 1.35
    expected.secondPass = LengthSecondPass(maximumCandidates: 12, tolerance: 0.05, refine: true, keepFirstPass: true)
    expected.rankingWeight = 200
    expected.rankingTolerance = 0.07
    expected.retryUncorrected = true
    expect(plain.length == expected && plain.retryWithDistanceField && plain.fieldRetryMemoryLimitBytes == 400_000_000,
           "drawings: the expected length correction, the distance-field retry and its 400 MB limit are the default")
    for config in [plain.forText, plain.uncorrected] {
        expect(config.length == LengthControlConfig() && !config.retryWithDistanceField,
               "text and uncorrected searches have no length correction and no distance-field retry")
    }
    let off = LengthControlConfig()
    expect(off.footDetourFactor == 1 && off.bicycleDetourFactor == 1 && off.rankingWeight == 0 && off.secondPass == nil
           && !off.retryUncorrected, "LengthControlConfig() is no correction")
    expect(expected.rankingPenalty(ratio: 1.05) == 0 && expected.rankingPenalty(ratio: 0.95) == 0
           && near(expected.rankingPenalty(ratio: 1.25), 200 * (log(1.25) - log(1.07)), 1e-9)
           && off.rankingPenalty(ratio: 1.5) == 0, "length penalty: nothing inside the tolerance, nothing when off")
    if quick { print("PASS length correction: expected defaults for drawings, none for text"); return }

    let heart = try ShapeTemplate.heart.normalizedShape()
    func ratio(_ o: ShapeMatchOutcome, km: Double) -> Double {
        province.graph.displayLengthMeters(of: o.routes[0].route) / (km * 1_000)
    }
    let base = try await match(heart, province, .foot, km: 8, config: plain.uncorrected)
    let controlled = try await match(heart, province, .foot, km: 8)
    expect(!controlled.routes.isEmpty && controlled.diagnostics.secondPassCount > 0 && controlled.diagnostics.secondPassCount <= 12,
           "the second pass routes some candidates again")
    expect(abs(ratio(controlled, km: 8) - 1) < abs(ratio(base, km: 8) - 1), "the length is closer to the request")
    var one = plain
    one.workerCount = 1
    let single = try await match(heart, province, .foot, km: 8, config: one)
    expect(routeLines(single) == routeLines(controlled), "the corrected search is deterministic across worker counts")
    // The length correction acts on route-length sizing only.
    let box = try ShapeSizing(mode: .boundingBox, targetKm: 2)
    let boxBase = try await ShapeMatcher(config: plain.uncorrected).match(shape: heart, province: province, profile: .foot, size: box)
    let boxDefault = try await ShapeMatcher().match(shape: heart, province: province, profile: .foot, size: box)
    expect(!boxBase.routes.isEmpty && routeLines(boxBase) == routeLines(boxDefault), "bounding-box sizing ignores the length correction")
    print(String(format: "PASS length correction: 8 km heart displayed/requested %.2f -> %.2f; deterministic; box sizing untouched",
                 ratio(base, km: 8), ratio(controlled, km: 8)))
}

/// The second routing pass with refinement and with replacement.
private func testSecondPass(province39: ShapeMatchProvince) async throws {
    let heart = try ShapeTemplate.heart.normalizedShape()
    let latticeScales = ShapeMatchConfig().placement.scales
    var replace = ShapeMatchConfig().uncorrected
    replace.length.secondPass = LengthSecondPass()
    let replaced = try await match(heart, province39, .foot, km: 8, config: replace)
    expect(replaced.diagnostics.secondPassCount > 0, "the replacing second pass runs")
    expect(!latticeScales.contains(replaced.routes[0].placement.scale), "replacement: the best route has a corrected size")
    var refine = replace
    refine.length.secondPass = LengthSecondPass(refine: true)
    let refined = try await match(heart, province39, .foot, km: 8, config: refine)
    expect(!refined.routes.isEmpty && routeLines(refined) != routeLines(replaced), "refinement changes where the second pass routes")
    var single = refine
    single.workerCount = 1
    let alone = try await match(heart, province39, .foot, km: 8, config: single)
    expect(routeLines(alone) == routeLines(refined), "the refined second pass is deterministic across worker counts")
    print("PASS second pass: replacement and refinement")
}

/// The retries (when they run, in which order), their progress and cancellation, and the memory guard.
private func testRetries(store: BundledProvincePackStore, province39: ShapeMatchProvince) async throws {
    let heart = try ShapeTemplate.heart.normalizedShape()
    let circle = try ShapeTemplate.circle.normalizedShape()
    let found = try await match(heart, province39, .foot, km: 8)
    expect(found.diagnostics.retries == 0 && found.diagnostics.fieldRetryEstimateBytes == 0 && !found.diagnostics.fieldRetrySkipped,
           "a found route is not searched again")

    // Distance-field retry: a Bingöl circle the lattice cannot place.
    let bingol = ShapeMatchProvince(graph: try store.loadGraph(for: "TR-12"))
    var lattice = ShapeMatchConfig()
    lattice.retryWithDistanceField = false
    lattice.length.retryUncorrected = false
    let nothing = try await match(circle, bingol, .foot, km: 5, config: lattice)
    if case .found = nothing.status { fail("TR-12 circle 5 km: the lattice is expected to find nothing") }
    var field = lattice
    field.placement.method = .distanceField
    let byField = try await match(circle, bingol, .foot, km: 5, config: field)
    let collector = ProgressCollector()
    let rescued = try await ShapeMatcher().match(shape: circle, province: bingol, profile: .foot,
                                                 size: try ShapeSizing(targetKm: 5), progress: { collector.add($0) })
    expect(!byField.routes.isEmpty && rescued.diagnostics.retries == 1 && routeLines(rescued) == routeLines(byField),
           "the retry returns what the distance-field placement finds")
    expect(!rescued.diagnostics.fieldRetrySkipped && rescued.diagnostics.fieldRetryEstimateBytes > 0, "Bingöl's field fits")

    // Progress of a search that widens: the first attempt stays below 100 %, the retry restarts the bar under its own phase.
    let events = collector.events
    guard let widened = events.firstIndex(where: { $0.phase == .widening }) else { fail("the retry reports the widening phase") }
    let first = events[..<widened], retry = events[widened...]
    expect(!first.isEmpty && first.allSatisfy { $0.percent < 100 }, "the bar does not reach 100 % before a retry")
    expect(retry.allSatisfy { $0.phase == .widening } && retry.first?.percent == 0, "every retry callback is the widening phase, from 0")
    expect(zip(first, first.dropFirst()).allSatisfy { $0.fraction <= $1.fraction }
           && zip(retry, retry.dropFirst()).allSatisfy { $0.percent < $1.percent }, "progress is monotone before and after widening")
    expect(retry.last?.percent == 100 && retry.filter { $0.percent == 100 }.count == 1 && retry.count > 2,
           "the retry reports progress and ends at 100 % only when the search is over")

    // Cancel while a retry runs.
    let box = TaskBox()
    let task = Task {
        try await ShapeMatcher().match(shape: circle, province: bingol, profile: .foot, size: try ShapeSizing(targetKm: 5),
                                       progress: { if $0.phase == .widening { box.cancel() } })
    }
    box.set { task.cancel() }
    do { _ = try await task.value; fail("cancelling during a retry must throw") }
    catch is CancellationError {}

    // Order: the field retry (still corrected) comes before the uncorrected one.
    expect(rescued.diagnostics.retries == 1, "field retry first")
    // The uncorrected retry: an absurd pre-scale leaves nothing to route; the search without correction is returned.
    var absurd = ShapeMatchConfig()
    absurd.length.footDetourFactor = 40      // an 8 km heart drawn 200 m long
    absurd.retryWithDistanceField = false
    absurd.minimumScore = 60
    let retried = try await match(heart, province39, .foot, km: 8, config: absurd)
    var strict = ShapeMatchConfig().uncorrected
    strict.minimumScore = 60
    let strictBase = try await match(heart, province39, .foot, km: 8, config: strict)
    expect(retried.diagnostics.retries == 1 && !retried.routes.isEmpty && routeLines(retried) == routeLines(strictBase),
           "the uncorrected retry returns what the search without correction finds")

    // Nothing helps: the first attempt's reason stands and both retries are counted.
    var hopeless = ShapeMatchConfig()
    hopeless.minimumScore = 99
    let failures = ProgressCollector()
    let failed = try await ShapeMatcher(config: hopeless).match(shape: circle, province: bingol, profile: .foot,
                                                                size: try ShapeSizing(targetKm: 5), progress: { failures.add($0) })
    var only = lattice
    only.minimumScore = 99
    let alone = try await match(circle, bingol, .foot, km: 5, config: only)
    expect(failed.diagnostics.retries == 2 && failed.status == alone.status && failed.routes.isEmpty,
           "no retry succeeds: the first status stands")
    let percents = failures.events.filter { $0.phase == .widening }.map(\.percent)
    expect(zip(percents, percents.dropFirst()).allSatisfy { $0 < $1 } && percents.last == 100 && percents.contains { $0 > 50 && $0 < 100 },
           "two retries share one bar")

    // Memory guard: with a limit below the estimate the field retry is left out.
    var guarded = ShapeMatchConfig()
    guarded.fieldRetryMemoryLimitBytes = rescued.diagnostics.fieldRetryEstimateBytes - 1
    let skipped = try await match(circle, bingol, .foot, km: 5, config: guarded)
    var uncorrectedOnly = ShapeMatchConfig()
    uncorrectedOnly.retryWithDistanceField = false
    let without = try await match(circle, bingol, .foot, km: 5, config: uncorrectedOnly)
    expect(skipped.diagnostics.fieldRetrySkipped && skipped.diagnostics.retries == 1 && skipped.status == without.status
           && routeLines(skipped) == routeLines(without), "over the limit the field is not built and the other retry still runs")
    guarded.fieldRetryMemoryLimitBytes = rescued.diagnostics.fieldRetryEstimateBytes
    let kept = try await match(circle, bingol, .foot, km: 5, config: guarded)
    expect(!kept.diagnostics.fieldRetrySkipped && routeLines(kept) == routeLines(rescued), "at the limit it still runs")

    // The cached rasters belong to a profile: a bicycle search after a foot search in the same province gives what it
    // gives on its own (component numbers differ per profile).
    var wide = field
    wide.retryWithDistanceField = false
    let shared = ShapeMatchProvince(graph: bingol.graph)
    _ = try await match(circle, shared, .foot, km: 20, config: wide)
    let after = try await match(circle, shared, .bicycle, km: 20, config: wide)
    let onItsOwn = try await match(circle, ShapeMatchProvince(graph: bingol.graph), .bicycle, km: 20, config: wide)
    expect(after.status == onItsOwn.status && routeLines(after) == routeLines(onItsOwn),
           "a distance-field search does not depend on the searches before it")
    // Before a retry only the rasters it will use stay cached: nothing of the other profile or of another radius.
    let both = shared.fields.fieldCount
    _ = ShapeMatcher.fieldSearchBytes(shape: circle, province: shared, profile: .bicycle, size: try ShapeSizing(targetKm: 20),
                                      config: ShapeMatchConfig())
    let kept20 = shared.fields.fieldCount
    _ = ShapeMatcher.fieldSearchBytes(shape: circle, province: shared, profile: .foot, size: try ShapeSizing(targetKm: 20),
                                      config: ShapeMatchConfig())
    expect(kept20 > 0 && kept20 < both && shared.fields.fieldCount == 0 && shared.fields.allocatedBytes == 0,
           "the retry drops the rasters of the other profile (\(both) -> \(kept20) -> \(shared.fields.fieldCount))")

    // The estimate against the rasters really built, and the provinces on each side of the limit.
    let size = try ShapeSizing(targetKm: 5)
    func estimate(_ province: ShapeMatchProvince) -> Int {
        ShapeMatcher.fieldSearchBytes(shape: circle, province: province, profile: .foot, size: size, config: ShapeMatchConfig())
    }
    let fresh = ShapeMatchProvince(graph: bingol.graph)
    _ = try await match(circle, fresh, .foot, km: 5, config: field)
    let strong = fresh.graph.strongComponents(for: .foot)
    var cells: [Int] = []
    for component in ShapeAligner.significantComponents(strong, config: ShapeMatchConfig().alignment) {
        let radius = 150.0
        if let built = DistanceField(graph: fresh.graph, strong: strong, component: component, radius: radius, cellMeters: 50) {
            cells.append(built.columns * built.rows)
        }
    }
    let rasters = DistanceField.estimatedSearchBytes(
        graph: fresh.graph, strong: strong, components: ShapeAligner.significantComponents(strong, config: ShapeMatchConfig().alignment),
        radius: 150, cellMeters: 50)
    expect(rasters == 2 * cells.reduce(0, +) + 32 * (cells.max() ?? 0), "estimate = 2 B per cell of every raster + 32 B per cell of the largest")
    expect(fresh.fields.allocatedBytes > 0 && fresh.fields.allocatedBytes < estimate(fresh), "the built rasters are part of the estimate")
    var report: [String] = []
    for (code, skips) in [("TR-12", false), ("TR-30", false), ("TR-39", false), ("TR-34", false), ("TR-06", true), ("TR-42", true)] {
        let bytes = estimate(ShapeMatchProvince(graph: try store.loadGraph(for: code)))
        expect((bytes > 400_000_000) == skips, "\(code): estimated \(bytes / 1_000_000) MB, expected \(skips ? "over" : "under") the limit")
        report.append("\(code) \(bytes / 1_000_000) MB")
    }
    print("PASS retries: distance field (progress, cancel, memory guard: \(report.joined(separator: ", "))), uncorrected, both failing")
}

// MARK: - Edge cases

private func testEdgeCases(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry], province39: ShapeMatchProvince,
                           quick: Bool) async throws {
    let circle = try ShapeTemplate.circle.normalizedShape()

    // Shape too large: a province boundary smaller than the shape.
    let tiny = ProvinceBoundary(polygons: [[[GeoPoint(latitude: 41.70, longitude: 27.20), GeoPoint(latitude: 41.70, longitude: 27.30),
                                            GeoPoint(latitude: 41.78, longitude: 27.30), GeoPoint(latitude: 41.78, longitude: 27.20)]]])
    let tooLarge = try await match(circle, ShapeMatchProvince(graph: province39.graph, boundary: tiny), .foot, km: 30, mode: .boundingBox)
    if case let .shapeTooLarge(required, available) = tooLarge.status {
        expect(required > available && tooLarge.routes.isEmpty, "too-large numbers")
        expect(tooLarge.status.summary == "shape too large for this province", "too-large summary")
    } else { fail("expected shapeTooLarge, got \(tooLarge.status.summary)") }
    // A shape larger than the province bbox without a boundary (graph bounds).
    let whole = try await match(circle, province39, .foot, km: 30, mode: .boundingBox)
    expect({ if case .shapeTooLarge = whole.status { return false } else { return true } }() || whole.routes.isEmpty, "30 km box in TR-39 handled")
    print("PASS shape too large: clear status with required/available metres")

    // No candidates / no roads near the outline (a single search: no retries).
    var strict = ShapeMatchConfig().uncorrected
    strict.placement.lowDensityMinNodes = 1_000_000
    let none = try await match(circle, province39, .foot, km: 5, config: strict)
    expect(none.status == .noSuitableRoute(.noCandidatePlacements) && none.routes.isEmpty, "no placements: \(none.status.summary)")
    var noRoads = ShapeMatchConfig().uncorrected
    noRoads.alignment.minimumSnapMeters = 0.5; noRoads.alignment.maximumSnapMeters = 0.5
    let nothing = try await match(circle, province39, .foot, km: 5, config: noRoads)
    expect(nothing.status == .noSuitableRoute(.noAlignedCandidates), "no roads near outline: \(nothing.status.summary)")
    var picky = ShapeMatchConfig().uncorrected
    picky.minimumScore = 101
    let belowMinimum = try await match(circle, province39, .foot, km: 5, config: picky)
    if case let .noSuitableRoute(.belowMinimumScore(best)) = belowMinimum.status { expect(best > 0 && best <= 100, "best score reported") }
    else { fail("expected belowMinimumScore, got \(belowMinimum.status.summary)") }
    print("PASS honest statuses: no placements, no roads near outline, below minimum score")

    // Small and large drawings, multi-stroke, both a template and a hand-drawn input.
    let polygon39 = try controlPolygon(for: province39.graph)
    for km in quick ? [3.0] : [1.0, 3.0, 12.0, 30.0] {
        let outcome = try await match(try ShapeTemplate.square.normalizedShape(), province39, .foot, km: km)
        validate(outcome, province: province39, profile: .foot, polygon: polygon39, label: "TR-39 square \(km) km", km: km)
        print(String(format: "PASS TR-39 square %.0f km foot: %@%@", km, outcome.status.summary,
                     outcome.routes.first.map { String(format: " (best %.1f)", $0.score) } ?? ""))
    }
    let equals = try ShapeNormalizer.normalize(strokes: [[pt(0.1, 0.3), pt(0.5, 0.3), pt(0.9, 0.3)], [pt(0.1, 0.7), pt(0.5, 0.7), pt(0.9, 0.7)]])
    let multi = try await match(equals, province39, .foot, km: 6)
    validate(multi, province: province39, profile: .foot, polygon: polygon39, label: "TR-39 two strokes", km: 6)
    if let best = multi.routes.first {
        expect(best.components.connectorScore != nil && best.components.connectorDetour != nil, "multi-stroke reports the connector")
        expect(best.components.closureScore == nil, "open shape has no closure score")
    } else { fail("two-stroke shape should be found in TR-39: \(multi.status.summary)") }
    print(String(format: "PASS multi-stroke: %@, best %.1f, connector detour ×%.2f", multi.status.summary, multi.routes[0].score, multi.routes[0].components.connectorDetour!))
    let line = try ShapeNormalizer.normalize(strokes: [[pt(0.1, 0.5), pt(0.5, 0.45), pt(0.9, 0.5)]])
    let open = try await match(line, province39, .foot, km: 4)
    validate(open, province: province39, profile: .foot, polygon: polygon39, label: "TR-39 line", km: 4)
    expect(open.routes.first?.components.closureScore == nil, "open line: no closure component")
    print("PASS single open stroke: \(open.status.summary)")

    // Sparse provinces: must return a well-formed outcome (found or an honest status).
    for code in quick ? ["TR-12"] : ["TR-30", "TR-12"] {
        guard provinces.contains(where: { $0.code == code }) else { continue }
        let province = ShapeMatchProvince(graph: try store.loadGraph(for: code))
        let polygon = try controlPolygon(for: province.graph)
        for template in [ShapeTemplate.circle, .heart] {
            for profile in quick ? [RoutingProfile.foot] : [.foot, .bicycle] {
                let outcome = try await match(try template.normalizedShape(), province, profile, km: 8)
                validate(outcome, province: province, profile: profile, polygon: polygon, label: "\(code) \(template) \(profile.kind)", km: 8)
                print(String(format: "PASS %@ %@ %@: %@%@", code, template.rawValue, profile.kind.rawValue, outcome.status.summary,
                             outcome.routes.first.map { String(format: " (best %.1f)", $0.score) } ?? ""))
            }
        }
    }
}

// MARK: - Self-check: a real loop from the graph must be found again

/// How the matched route relates to the source loop.
private struct LoopComparison {
    let overlap: Double          // shared edge length / loop length
    let frechetRatio: Double     // Fréchet distance (best start rotation) / loop size
    var similar: Bool { overlap >= 0.4 || frechetRatio <= 0.12 }
}

private func compare(_ result: ShapeMatchResult, with loop: Route, graph: RoutingGraph) -> LoopComparison {
    let loopEdges = Set(loop.edges.map(\.edgeID))
    var shared = 0.0, loopLength = 0.0
    for edge in loopEdges { loopLength += graph.edgeLength(at: edge) }
    for edge in Set(result.route.edges.map(\.edgeID)) where loopEdges.contains(edge) { shared += graph.edgeLength(at: edge) }
    let plane = LocalPlane(origin: loop.points[0])
    let a = ShapeNormalizer.resample(loop.points.map(plane.point), count: 160)
    let b = ShapeNormalizer.resample(result.route.points.map(plane.point), count: 160)
    let size = max(a.map(\.x).max()! - a.map(\.x).min()!, a.map(\.y).max()! - a.map(\.y).min()!)
    var best = Double.infinity
    for shift in stride(from: 0, to: 160, by: 8) {          // the match may start elsewhere on the loop
        best = min(best, PlanarGeometry.discreteFrechet(a, Array(b[shift...] + b[..<shift])))
    }
    return LoopComparison(overlap: shared / loopLength, frechetRatio: best / size)
}

/// Score of the source loop's own shape placed exactly on it (a lower bound for what a search can reach).
private func sourceScore(loop: Route, shape: NormalizedShape, sizing: ShapeSizing, graph: RoutingGraph,
                         profile: RoutingProfile) -> Double? {
    let plane = LocalPlane(origin: loop.points[0])
    let planar = loop.points.map(plane.point)
    let center = plane.geo(ShapePoint(x: (planar.map(\.x).min()! + planar.map(\.x).max()!) / 2,
                                      y: (planar.map(\.y).min()! + planar.map(\.y).max()!) / 2))
    let router = Router(graph: graph)
    let strong = graph.strongComponents(for: profile)
    let config = ShapeMatchConfig().uncorrected
    let meters = shape.scaledPoints(sizing: sizing)
    let size = max(meters.map(\.x).max()! - meters.map(\.x).min()!, meters.map(\.y).max()! - meters.map(\.y).min()!)
    let snap = config.alignment.snapRadius(shapeSizeMeters: size)
    let tangents = ShapeAligner.tangents(of: meters, jumpSegments: shape.jumpSegments)
    guard let aligned = ShapeAligner.align(PlacementCandidate(index: 0, center: center, scale: 1), shapeMeters: meters,
                                           tangents: tangents, graph: graph, strong: strong, components: [0],
                                           snapRadius: snap, config: config.alignment) else {
        print("    (source loop: alignment rejected the exact placement)"); return nil
    }
    guard let scored = ShapeMatcher.routeAndScore(aligned, index: 0, shape: shape, shapeMeters: meters, tangents: tangents,
                                                  totalLength: shape.totalLengthMeters(sizing: sizing), snapRadius: snap,
                                                  router: router, strong: strong, profile: profile,
                                                  workspace: router.makeWorkspace(), config: config) else {
        print("    (source loop: routing failed at the exact placement)"); return nil
    }
    return scored.components.score
}

private func testSelfCheck(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry], quick: Bool) async throws {
    let cases: [(String, RoutingProfile, Int)] = quick ? [("TR-39", .foot, 3)] : [("TR-39", RoutingProfile.foot, 5), ("TR-06", .foot, 5), ("TR-34", .foot, 5),
                                   ("TR-39", .bicycle, 4), ("TR-06", .bicycle, 4), ("TR-34", .bicycle, 4)]
    for (code, profile, loops) in cases {
        guard let entry = provinces.first(where: { $0.code == code }) else { continue }
        let graph = try store.loadGraph(for: code)
        let province = ShapeMatchProvince(graph: graph)
        let polygon = try controlPolygon(for: graph)
        var rng = SplitMix64(seed: 0x10_0F ^ UInt64(entry.plate) ^ (profile.kind == .foot ? 0 : 0xB1))
        var asGood = 0, localFound = 0, localHigh = 0, similarGlobal = 0
        var tested = 0
        for seed in 0..<loops {
            guard let loop = realLoop(graph: graph, profile: profile, rng: &rng) else { continue }
            tested += 1
            let shape = try ShapeNormalizer.normalize(strokes: canvasStrokes(from: loop.points))
            let sizing = try ShapeSizing(targetKm: min(max(loop.lengthMeters / 1000, 1), 30))
            guard let source = sourceScore(loop: loop, shape: shape, sizing: sizing, graph: graph, profile: profile) else {
                fail("\(code) \(profile.kind) loop \(seed): the source loop could not be re-routed at its exact place")
            }

            // (a) Whole province: the best result must be at least as good as the source loop's own score
            //     (or be the source loop); in a dense network other places may fit equally well.
            // (a) is skipped in the quick suite (the neighbourhood search below is the core check).
            let outcome = quick ? ShapeMatchOutcome(status: .noSuitableRoute(.noAlignedCandidates), routes: [], diagnostics: ShapeMatchDiagnostics())
                                : try await match(shape, province, profile, km: sizing.targetKm, config: ShapeMatchConfig().uncorrected)
            if !quick {
                validate(outcome, province: province, profile: profile, polygon: polygon, label: "\(code) \(profile.kind) loop \(seed)",
                         config: ShapeMatchConfig().uncorrected)
            }
            let best = outcome.routes.first
            let globalComparison = best.map { compare($0, with: loop, graph: graph) }
            if let best, best.score >= source - 8 || globalComparison!.similar { asGood += 1 }
            if globalComparison?.similar == true { similarGlobal += 1 }

            // (b) Search restricted to the loop's neighbourhood: the matcher must find the loop itself.
            let plane = LocalPlane(origin: loop.points[0])
            let planar = loop.points.map(plane.point)
            let minX = planar.map(\.x).min()!, maxX = planar.map(\.x).max()!
            let minY = planar.map(\.y).min()!, maxY = planar.map(\.y).max()!
            let margin = 0.7 * max(maxX - minX, maxY - minY) + 200
            let box = ProvinceBoundary(polygons: [[[plane.geo(ShapePoint(x: minX - margin, y: minY - margin)),
                                                     plane.geo(ShapePoint(x: maxX + margin, y: minY - margin)),
                                                     plane.geo(ShapePoint(x: maxX + margin, y: maxY + margin)),
                                                     plane.geo(ShapePoint(x: minX - margin, y: maxY + margin))]]])
            var localConfig = ShapeMatchConfig().uncorrected
            localConfig.placement.baseStepMeters = 200          // the 1 km lattice would not even fit into this small area
            localConfig.placement.sparseStepFactor = 1; localConfig.placement.mediumStepFactor = 1
            let local = try await match(shape, ShapeMatchProvince(graph: graph, boundary: box), profile, km: sizing.targetKm,
                                        config: localConfig)
            var localLine = "no result"
            if let found = local.routes.first {
                let comparison = compare(found, with: loop, graph: graph)
                localLine = String(format: "best %.1f (overlap %.0f%%, Fréchet %.1f%%)", found.score, 100 * comparison.overlap, 100 * comparison.frechetRatio)
                if comparison.similar { localFound += 1 }
                if comparison.similar || found.score >= source - 8 { localHigh += 1 }
            }
            print(String(format: "  %@ %@ loop %d: %.2f km, source score %.1f | province best %@ (%d results, %.2f s) | neighbourhood %@",
                         code, profile.kind.rawValue, seed, loop.lengthMeters / 1000, source,
                         best.map { String(format: "%.1f%@", $0.score, globalComparison!.similar ? " = source" : "") } ?? "none",
                         outcome.routes.count, outcome.diagnostics.timings.totalSeconds, localLine))
        }
        expect(tested >= 2, "\(code) \(profile.kind): only \(tested) real loops found")
        let loops = tested
        print("  \(code) \(profile.kind.rawValue): province search as good as the source \(asGood)/\(loops) (same place \(similarGlobal)); neighbourhood search: same loop \(localFound)/\(loops), same or as good \(localHigh)/\(loops)")
        // Thresholds are deliberately modest (60%): in a dense street network many places fit a shape
        // about equally well and the routing-free alignment cannot always rank the exact place into
        // the routed finalists (see docs/SHAPE-MATCHING.md, limitations).
        expect(quick || asGood * 10 >= loops * 6, "\(code) \(profile.kind): province search matched the source loop's score in only \(asGood)/\(loops)")
        expect(localHigh * 10 >= loops * 6, "\(code) \(profile.kind): neighbourhood search found the source loop or better in only \(localHigh)/\(loops)")
        print("PASS self-check \(code) \(profile.kind.rawValue)")
    }
}

// MARK: - Pack boundary

/// Test-side encoder for the boundary section (same layout as `encode_boundary` in Tools/build_graph.py), so the
/// decoder can be tested with multipart, hole, escape-record and corrupt inputs without any external file.
private struct ByteWriter {
    var data = Data()
    mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func i16(_ value: Int16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func i32(_ value: Int32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
}

private func micro(_ degrees: Double) -> Int { Int((degrees * OGPXFormat.coordinateScale).rounded()) }

private func encodePolygons(_ polygons: [[[GeoPoint]]]) -> Data {
    var out = ByteWriter()
    out.u16(UInt16(polygons.count))
    for rings in polygons {
        out.u16(UInt16(rings.count))
        for ring in rings {
            out.u32(UInt32(ring.count))                              // no closing point
            var lat = micro(ring[0].latitude), lon = micro(ring[0].longitude)
            out.i32(Int32(lat)); out.i32(Int32(lon))
            for point in ring.dropFirst() {
                let dLat = micro(point.latitude) - lat, dLon = micro(point.longitude) - lon
                if (-32767...32767).contains(dLat) && (-32767...32767).contains(dLon) {
                    out.i16(Int16(dLat)); out.i16(Int16(dLon))
                } else {                                             // escape record: marker + int32 deltas
                    out.i16(OGPXFormat.geometryEscapeMarker); out.i32(Int32(dLat)); out.i32(Int32(dLon))
                }
                lat += dLat; lon += dLon
            }
        }
    }
    return out.data
}

/// A copy of `graph`'s pack with its boundary section replaced (`section == nil` removes the section and the flag).
private func repacked(_ graph: RoutingGraph, section: Data?) -> Data {
    let h = graph.header
    // Everything before the boundary section; the display sections follow it and would move, so the copy has none (flags and fields cleared).
    var data = Data(graph.data.prefix(h.boundaryOffset))
    func store<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        data.withUnsafeMutableBytes { $0.storeBytes(of: value.littleEndian, toByteOffset: offset, as: T.self) }
    }
    let displayFlags = OGPXFormat.HeaderFlag.displayGeometry | OGPXFormat.HeaderFlag.displayLayer
    store(UInt16(h.flags) & ~displayFlags, at: OGPXFormat.HeaderOffset.flags)
    for offset in [OGPXFormat.HeaderOffset.displayGeometryByteCount, OGPXFormat.HeaderOffset.displayLayerByteCount] { store(UInt32(0), at: offset) }
    for offset in [OGPXFormat.HeaderOffset.displayGeometryOffset, OGPXFormat.HeaderOffset.displayLayerOffset] { store(UInt64(0), at: offset) }
    if let section {
        data.append(section)
        store(UInt32(section.count), at: OGPXFormat.HeaderOffset.boundaryByteCount)
    } else {
        store(UInt16(h.flags) & ~(OGPXFormat.HeaderFlag.boundary | displayFlags), at: OGPXFormat.HeaderOffset.flags)
        store(UInt32(0), at: OGPXFormat.HeaderOffset.boundaryByteCount)
        store(UInt64(0), at: OGPXFormat.HeaderOffset.boundaryOffset)
    }
    return data
}

private func boundarySection(control: [[[GeoPoint]]], display: [[[GeoPoint]]]) -> Data {
    let controlBlock = encodePolygons(control), displayBlock = encodePolygons(display)
    var out = ByteWriter()
    out.u32(UInt32(controlBlock.count)); out.u32(UInt32(displayBlock.count))
    return out.data + controlBlock + displayBlock
}

private func testPackBoundary(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry], quick: Bool) throws {
    // The comparison with the source GeoJSON (Tools/data/work) lives in the Python tests (`TestBoundarySection`);
    // everything here uses only the packs in the routing directory.
    var checked = 0
    var controlPoints = 0, displayPoints = 0, boundaryBytes = 0, multipart = 0, withHoles = 0
    for entry in provinces where !quick || quickProvinceCodes.contains(entry.code) {
        let graph = try store.loadGraph(for: entry.code)
        guard graph.hasBoundary, let pack = try graph.readBoundary() else { fail("\(entry.code): pack has no boundary section") }
        boundaryBytes += graph.header.boundaryByteCount
        for (label, polygons) in [("control", pack.control), ("display", pack.display)] {
            expect(!polygons.isEmpty, "\(entry.code) \(label): no polygon parts")
            for (partIndex, rings) in polygons.enumerated() {
                expect(!rings.isEmpty, "\(entry.code) \(label) part \(partIndex): no outer ring")
                for (ringIndex, ring) in rings.enumerated() {
                    let ringLabel = "\(entry.code) \(label) part \(partIndex) ring \(ringIndex)"
                    expect(ring.count >= 3, "\(ringLabel): fewer than 3 points")
                    expect(ring.first != ring.last, "\(ringLabel): closing point stored explicitly (closure must be implicit)")
                    for point in ring {
                        expect(point.latitude > 35 && point.latitude < 43 && point.longitude > 25 && point.longitude < 46,
                               "\(ringLabel): point outside Turkey \(point)")
                        // Coordinates are exact multiples of 1e-6 degrees (they are stored as int32 microdegrees).
                        expect(abs(point.latitude * 1e6 - (point.latitude * 1e6).rounded()) < 1e-3
                               && abs(point.longitude * 1e6 - (point.longitude * 1e6).rounded()) < 1e-3,
                               "\(ringLabel): coordinate is not a multiple of 1e-6")
                    }
                }
            }
        }
        if pack.control.count > 1 { multipart += 1 }
        if pack.control.contains(where: { $0.count > 1 }) { withHoles += 1 }
        let all = pack.control.flatMap { $0.flatMap { $0 } }
        let displayAll = pack.display.flatMap { $0.flatMap { $0 } }
        // The graph lies inside the control polygon's bounding box (graph nodes are clipped to the polygon),
        // and the display polygon covers the same area (it is only simplified more coarsely).
        let minLat = all.map(\.latitude).min()!, maxLat = all.map(\.latitude).max()!
        let minLon = all.map(\.longitude).min()!, maxLon = all.map(\.longitude).max()!
        let b = graph.bounds
        expect(b.minLatitude >= minLat - 1e-4 && b.maxLatitude <= maxLat + 1e-4 && b.minLongitude >= minLon - 1e-4
               && b.maxLongitude <= maxLon + 1e-4, "\(entry.code): graph bounds outside the control polygon")
        expect(abs(displayAll.map(\.latitude).min()! - minLat) < 2e-3 && abs(displayAll.map(\.latitude).max()! - maxLat) < 2e-3
               && abs(displayAll.map(\.longitude).min()! - minLon) < 2e-3 && abs(displayAll.map(\.longitude).max()! - maxLon) < 2e-3,
               "\(entry.code): display polygon extent differs from the control polygon")
        expect(displayAll.count <= all.count, "\(entry.code): display polygon has more points than the control polygon")
        // A sample of graph nodes lies inside the control polygon (5 m tolerance, as in the pipeline invariants).
        let polygon = ProvincePolygon(packControl: pack.control)
        for node in stride(from: 0, to: graph.nodeCount, by: max(1, graph.nodeCount / 200)) {
            let p = graph.coordinate(at: node)
            expect(polygon.contains(p) || polygon.boundaryDistanceMeters(p) < 5.5, "\(entry.code): node \(node) outside the control polygon")
        }
        controlPoints += all.count
        displayPoints += displayAll.count
        checked += 1
    }
    expect(quick || multipart > 0, "full suite: no multipart province found")

    // Multipart parsing, holes and the escape record, with a synthetic section (no external file).
    let graph = try store.loadGraph(for: "TR-39")
    func g(_ latMicro: Int, _ lonMicro: Int) -> GeoPoint {
        GeoPoint(latitude: Double(latMicro) / OGPXFormat.coordinateScale, longitude: Double(lonMicro) / OGPXFormat.coordinateScale)
    }
    let outer = [g(41_000_000, 27_000_000), g(41_000_000, 27_400_000), g(41_400_000, 27_400_000), g(41_400_000, 27_000_000)]
    let hole = [g(41_100_000, 27_100_000), g(41_100_000, 27_200_000), g(41_200_000, 27_200_000)]
    // The second part jumps by more than an int16 delta (escape record) and by exactly -32768 in latitude
    // (the marker value itself must be escaped, not read as a delta).
    let island = [g(36_000_000, 30_000_000), g(36_000_000 - 32_768, 30_000_100), g(38_500_000, 44_000_000), g(38_500_000, 30_000_000)]
    let synthetic = (control: [[outer, hole], [island]], display: [[outer]])
    let syntheticGraph = try RoutingGraph.load(data: repacked(graph, section: boundarySection(control: synthetic.control, display: synthetic.display)))
    guard let decoded = try syntheticGraph.readBoundary() else { fail("synthetic boundary not found") }
    expect(decoded.control == synthetic.control, "multipart control polygon (2 parts, hole, escape records) does not round-trip")
    expect(decoded.display == synthetic.display, "display polygon does not round-trip")
    expect(ShapeMatchProvince(graph: syntheticGraph).boundarySource == .pack, "valid synthetic section: boundary source is the pack")

    // Malformed boundary sections are rejected, not trapped.
    let original = graph.data
    func mutated(_ change: (inout Data) -> Void) -> Data { var copy = original; change(&copy); return copy }
    let h = graph.header
    func expectLoadFails(_ data: Data, _ label: String) {
        do { _ = try RoutingGraph.load(data: data); fail("\(label) must be rejected") } catch {}
    }
    expectLoadFails(mutated { $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(h.boundaryByteCount + 7).littleEndian, toByteOffset: OGPXFormat.HeaderOffset.boundaryByteCount, as: UInt32.self) } }, "wrong boundary byte count")
    expectLoadFails(mutated { $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt64(h.boundaryOffset + 4).littleEndian, toByteOffset: OGPXFormat.HeaderOffset.boundaryOffset, as: UInt64.self) } }, "wrong boundary offset")
    expectLoadFails(mutated { $0.removeLast(5) }, "truncated boundary")
    expectLoadFails(mutated { $0.withUnsafeMutableBytes { $0.storeBytes(of: (UInt16(h.flags) & ~OGPXFormat.HeaderFlag.boundary).littleEndian, toByteOffset: OGPXFormat.HeaderOffset.flags, as: UInt16.self) } }, "boundary fields without the flag")
    expectLoadFails(mutated { $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(0).littleEndian, toByteOffset: OGPXFormat.HeaderOffset.boundaryByteCount, as: UInt32.self) } }, "boundary flag set but byte count zero")
    expectLoadFails(mutated { $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt64(0).littleEndian, toByteOffset: OGPXFormat.HeaderOffset.boundaryOffset, as: UInt64.self) } }, "boundary flag set but offset zero")
    // Corrupt inner block lengths: the graph loads (the section is opaque) but decoding must throw.
    let corrupt = try RoutingGraph.load(data: mutated {
        $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(0xFFFF).littleEndian, toByteOffset: h.boundaryOffset, as: UInt32.self) }
    })
    do { _ = try corrupt.readBoundary(); fail("corrupt block length must throw") } catch {}
    let ringCorrupt = try RoutingGraph.load(data: mutated {
        // First ring's point count: part count (2 B) + ring count (2 B) after the 8-byte section header.
        $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(0x7FFF_FFFF).littleEndian, toByteOffset: h.boundaryOffset + 8 + 4, as: UInt32.self) }
    })
    do { _ = try ringCorrupt.readBoundary(); fail("corrupt ring length must throw") } catch {}
    print("PASS pack boundary: \(checked) provinces (structure, closure, 1e-6 grid, bounds, node containment; \(multipart) multipart, \(withHoles) with holes), \(controlPoints) control / \(displayPoints) display points, \(boundaryBytes) bytes; synthetic multipart/hole/escape round trip; malformed sections rejected")
}

/// The matcher's three boundary states: a pack without a boundary section runs without an
/// outline and says so; a pack whose boundary section is corrupt is refused with `.invalidPack`.
private func testBoundaryStates(store: BundledProvincePackStore, province39: ShapeMatchProvince) async throws {
    let heart = try ShapeTemplate.heart.normalizedShape()
    let graph = province39.graph

    // Valid pack: the outline comes from the pack.
    expect(province39.boundarySource == .pack && province39.boundary != nil, "TR-39 boundary comes from the pack")
    let normal = try await match(heart, province39, .foot, km: 5)
    expect(normal.diagnostics.boundarySource == .pack, "outcome records the pack boundary")
    guard case .found = normal.status else { fail("TR-39 heart should be found: \(normal.status.summary)") }

    // Pack without a boundary section: loads, proceeds without an outline, the outcome records it.
    let noBoundaryGraph = try RoutingGraph.load(data: repacked(graph, section: nil))
    expect(!noBoundaryGraph.hasBoundary, "repacked pack has no boundary section")
    let noBoundary = ShapeMatchProvince(graph: noBoundaryGraph)
    expect(noBoundary.boundary == nil && noBoundary.boundarySource == .missing, "missing boundary section: source is .missing")
    let without = try await match(heart, noBoundary, .foot, km: 5)
    expect(without.diagnostics.boundarySource == .missing, "outcome records that the boundary was missing")
    if case .invalidPack = without.status { fail("a pack without a boundary section must not be refused") }
    guard case .found = without.status else { fail("heart without an outline should still be found in TR-39: \(without.status.summary)") }

    // Corrupt boundary section (flag set): refused, nothing searched.
    let h = graph.header
    func corruptedPack(_ label: String, _ change: (inout Data) -> Void) throws {
        var data = graph.data
        change(&data)
        let province = ShapeMatchProvince(graph: try RoutingGraph.load(data: data))
        guard case let .invalid(reason) = province.boundarySource, province.boundary == nil, !reason.isEmpty else {
            fail("\(label): corrupt boundary must give boundarySource .invalid, got \(province.boundarySource)")
        }
    }
    try corruptedPack("block length") {
        $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(0xFFFF).littleEndian, toByteOffset: h.boundaryOffset, as: UInt32.self) }
    }
    try corruptedPack("ring point count") {
        $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(0x7FFF_FFFF).littleEndian, toByteOffset: h.boundaryOffset + 8 + 4, as: UInt32.self) }
    }
    var ringCorrupt = graph.data
    ringCorrupt.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(0x7FFF_FFFF).littleEndian, toByteOffset: h.boundaryOffset + 8 + 4, as: UInt32.self) }
    let corruptProvince = ShapeMatchProvince(graph: try RoutingGraph.load(data: ringCorrupt))
    let refused = try await match(heart, corruptProvince, .foot, km: 5)
    guard case let .invalidPack(reason) = refused.status else { fail("corrupt boundary must give .invalidPack, got \(refused.status.summary)") }
    expect(!reason.isEmpty && refused.status.summary.contains("invalid province pack"), "invalidPack carries a reason")
    expect(refused.routes.isEmpty && refused.diagnostics.candidateCount == 0 && refused.diagnostics.routedCount == 0,
           "a refused pack must not be searched")
    if case .invalid = refused.diagnostics.boundarySource {} else { fail("outcome records the invalid boundary") }
    print("PASS boundary states: pack -> .pack, no section -> .missing (search proceeds), corrupt section -> .invalidPack (nothing searched)")
}

// MARK: - Distance field

private func testDistanceField(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry],
                               province39: ShapeMatchProvince, quick: Bool) async throws {
    let graph = province39.graph
    let strong = graph.strongComponents(for: .foot)
    let radius = 150.0, cell = 50.0
    guard let field = province39.fields.field(graph: graph, strong: strong, component: 0, radius: radius, cellMeters: cell) else {
        fail("no distance field for TR-39 component 0")
    }
    expect(province39.fields.field(graph: graph, strong: strong, component: 0, radius: radius, cellMeters: cell) === field, "field cached")
    expect(province39.fields.fieldCount == 1 && province39.fields.allocatedBytes == field.allocatedBytes, "cache accounting")

    // The field agrees with exact nearest-road queries at the cell centres.
    var rng = SplitMix64(seed: 0xF1E1D)
    var compared = 0, withRoad = 0, directionMismatch = 0, fieldOnly = 0
    for _ in 0..<3_000 {
        let column = Int.random(in: 0..<field.columns, using: &rng), row = Int.random(in: 0..<field.rows, using: &rng)
        let center = field.plane.geo(ShapePoint(x: field.minX + (Double(column) + 0.5) * cell, y: field.minY + (Double(row) + 0.5) * cell))
        let index = row * field.columns + column
        let q = field.distance[index]
        let exact = graph.nearestRoad(to: center, strongComponents: strong, componentID: 0, maxDistanceMeters: radius)
        compared += 1
        if let exact {
            withRoad += 1
            expect(q != DistanceField.noRoad, "field misses a road at distance \(exact.distanceMeters)")
            let fieldDistance = Double(q) * field.distanceStep
            expect(fieldDistance <= exact.distanceMeters + field.distanceStep + 2.0,
                   "field distance \(fieldDistance) is farther than the exact \(exact.distanceMeters)")
            if fieldDistance < exact.distanceMeters - field.distanceStep - 2.0 { fieldOnly += 1; continue }   // closer long edge only the field sees
            let code = Int(field.direction[index])
            let east = Double(DistanceField.directionEast[code]), north = Double(DistanceField.directionNorth[code])
            let sine = abs(east * exact.directionNorth - north * exact.directionEast)
            if sine > 0.05 && exact.distanceMeters > 3 { directionMismatch += 1 }       // junction ties may pick another road
        } else {
            // The field also sees long edges whose end nodes are far from the cell (nearestRoad finds edges
            // through nodes within radius + 250 m); such cells are rare and only in sparse areas.
            if q != DistanceField.noRoad && Double(q) * field.distanceStep < radius - field.distanceStep - 2.0 { fieldOnly += 1 }
        }
    }
    expect(withRoad > 300, "field test needs road cells (\(withRoad))")
    expect(Double(fieldOnly) <= 0.08 * Double(compared), "field sees roads that exact queries do not in \(fieldOnly)/\(compared) cells")
    expect(Double(directionMismatch) <= 0.03 * Double(withRoad), "field directions differ from exact in \(directionMismatch)/\(withRoad) cells")
    print("PASS distance field (TR-39, \(field.columns)×\(field.rows) cells, \(field.allocatedBytes / 1_000_000) MB): equals exact nearest-road queries (\(withRoad)/\(compared) cells with a road, \(directionMismatch) direction mismatches, \(fieldOnly) long-edge cells only the field sees)")

    // Square-window minimum equals brute force.
    var values = (0..<(37 * 29)).map { _ in Double.random(in: 0..<100, using: &rng) }
    for index in stride(from: 0, to: values.count, by: 7) { values[index] = .infinity }
    for half in [1, 3, 6] {
        let fast = FieldPlacer.squareWindowMinimum(values, width: 37, height: 29, half: half)
        for j in 0..<29 {
            for i in 0..<37 {
                var best = Double.infinity
                for dj in max(0, j - half)...min(28, j + half) { for di in max(0, i - half)...min(36, i + half) { best = min(best, values[dj * 37 + di]) } }
                expect(fast[j * 37 + i] == best, "window minimum half \(half) at \(i),\(j)")
            }
        }
    }
    print("PASS square-window minimum equals brute force")

    // The matcher with the distance-field placement.
    var config = ShapeMatchConfig()
    config.placement.method = .distanceField
    let polygon39 = try controlPolygon(for: graph)
    let heart = try ShapeTemplate.heart.normalizedShape()
    let outcome = try await match(heart, province39, .foot, km: 5, config: config)
    validate(outcome, province: province39, profile: .foot, polygon: polygon39, label: "TR-39 heart (distance field)", config: config)
    expect(!outcome.routes.isEmpty, "distance-field heart found")
    expect(outcome.diagnostics.baseStepMeters == 50 && outcome.diagnostics.candidateCount > 10_000, "field search covers the province at 50 m")
    func fingerprint(_ o: ShapeMatchOutcome) -> [String] {
        o.routes.map { "\($0.score)|\($0.route.edges.map(\.edgeID))|\($0.placement.center.latitude),\($0.placement.center.longitude),\($0.placement.scale)" }
    }
    for workers in quick ? [3] : [1, 3] {
        var other = config
        other.workerCount = workers
        let again = try await match(heart, province39, .foot, km: 5, config: other)
        expect(fingerprint(again) == fingerprint(outcome), "distance-field result depends on the worker count (\(workers))")
    }
    let task = Task { try await match(heart, province39, .foot, km: 5, config: config) }
    task.cancel()
    do { _ = try await task.value; fail("cancelled field search must throw") } catch is CancellationError {}
    if !quick {
        let bike = try await match(heart, province39, .bicycle, km: 5, config: config)
        validate(bike, province: province39, profile: .bicycle, polygon: polygon39, label: "TR-39 heart bicycle (distance field)", config: config)
        expect(!bike.routes.isEmpty, "distance-field bicycle heart found")
    }
    // Honest statuses survive the method switch.
    var picky = config
    picky.minimumScore = 101
    let below = try await match(heart, province39, .foot, km: 5, config: picky)
    if case .noSuitableRoute(.belowMinimumScore) = below.status {} else { fail("distance field: expected belowMinimumScore, got \(below.status.summary)") }
    var noRoads = config
    noRoads.alignment.minimumSnapMeters = 0.5; noRoads.alignment.maximumSnapMeters = 0.5
    let nothing = try await match(heart, province39, .foot, km: 5, config: noRoads)
    expect(nothing.routes.isEmpty && { if case .noSuitableRoute = nothing.status { return true } else { return false } }(), "distance field: no roads near the outline")
    print(String(format: "PASS distance-field matcher: %@ (best %.1f) in %.2f s incl. field build; deterministic across worker counts, cancellable, both profiles, honest statuses",
                 outcome.status.summary, outcome.routes[0].score, outcome.diagnostics.timings.totalSeconds))

    // Real loops in their neighbourhood: found again (or something as good) with the distance field too.
    var loopRng = SplitMix64(seed: 0x10_0F ^ 39)
    var tested = 0, good = 0
    for _ in 0..<(quick ? 2 : 5) {
        guard let loop = realLoop(graph: graph, profile: .foot, rng: &loopRng) else { continue }
        tested += 1
        let shape = try ShapeNormalizer.normalize(strokes: canvasStrokes(from: loop.points))
        let sizing = try ShapeSizing(targetKm: min(max(loop.lengthMeters / 1000, 1), 30))
        guard let source = sourceScore(loop: loop, shape: shape, sizing: sizing, graph: graph, profile: .foot) else { continue }
        let plane = LocalPlane(origin: loop.points[0])
        let planar = loop.points.map(plane.point)
        let minX = planar.map(\.x).min()!, maxX = planar.map(\.x).max()!, minY = planar.map(\.y).min()!, maxY = planar.map(\.y).max()!
        let margin = 0.7 * max(maxX - minX, maxY - minY) + 200
        let box = ProvinceBoundary(polygons: [[[plane.geo(ShapePoint(x: minX - margin, y: minY - margin)),
                                                 plane.geo(ShapePoint(x: maxX + margin, y: minY - margin)),
                                                 plane.geo(ShapePoint(x: maxX + margin, y: maxY + margin)),
                                                 plane.geo(ShapePoint(x: minX - margin, y: maxY + margin))]]])
        let local = try await match(shape, ShapeMatchProvince(graph: graph, boundary: box), .foot, km: sizing.targetKm, config: config.uncorrected)
        if let found = local.routes.first, compare(found, with: loop, graph: graph).similar || found.score >= source - 8 { good += 1 }
    }
    expect(tested >= 2 && good * 10 >= tested * 6, "distance-field neighbourhood search found the loop or better in only \(good)/\(tested)")
    print("PASS distance field self-check: neighbourhood search finds the real loop or better in \(good)/\(tested)")
}
