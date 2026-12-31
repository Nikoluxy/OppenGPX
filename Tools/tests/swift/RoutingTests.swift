import Foundation

// Router tests. Compiled together with main.swift and OppenGPX/Core.
// Uses `expect` / `fail` from main.swift.

// MARK: - Deterministic RNG

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Reference Dijkstra (independent of Router; public API only)

/// Edge-based Dijkstra with the same cost model (state = directed edge,
/// h = 0, dictionary storage, its own heap). Returns the optimal cost or nil.
func referenceDijkstraCost(graph: RoutingGraph, from start: Int, to target: Int, profile: RoutingProfile) -> Double? {
    if start == target { return 0 }
    if graph.componentID(ofNode: start) != graph.componentID(ofNode: target) { return nil }

    struct Item { let cost: Double; let state: Int }
    var heap: [Item] = []
    func push(_ item: Item) {
        heap.append(item)
        var i = heap.count - 1
        while i > 0 {
            let p = (i - 1) / 2
            if heap[p].cost <= heap[i].cost { break }
            heap.swapAt(p, i)
            i = p
        }
    }
    func pop() -> Item? {
        guard !heap.isEmpty else { return nil }
        heap.swapAt(0, heap.count - 1)
        let top = heap.removeLast()
        var i = 0
        while true {
            let l = 2 * i + 1, r = l + 1
            var m = i
            if l < heap.count && heap[l].cost < heap[m].cost { m = l }
            if r < heap.count && heap[r].cost < heap[m].cost { m = r }
            if m == i { break }
            heap.swapAt(i, m)
            i = m
        }
        return top
    }
    func directions(edge: RoutingEdge, at node: Int) -> [Bool] {
        if edge.nodeA == edge.nodeB { return [true, false] }
        return [edge.nodeA == node]
    }
    func baseCost(_ edge: RoutingEdge, forward: Bool) -> Double? {
        guard profile.canTraverse(flags: edge.flags, forward: forward) else { return nil }
        let multiplier = profile.costMultiplier(highway: edge.highwayClass, surface: edge.surfaceClass)
        guard multiplier.isFinite else { return nil }
        return edge.lengthMeters * multiplier
    }

    var best: [Int: Double] = [:]
    let startNode = graph.node(at: start)
    for index in startNode.firstAdjacency..<(startNode.firstAdjacency + startNode.adjacencyCount) {
        let edge = graph.edge(at: graph.adjacency(at: index).edgeID)
        for forward in directions(edge: edge, at: start) {
            guard let cost = baseCost(edge, forward: forward) else { continue }
            let state = 2 * edge.id + (forward ? 0 : 1)
            if cost < best[state] ?? .infinity {
                best[state] = cost
                push(Item(cost: cost, state: state))
            }
        }
    }
    while let item = pop() {
        guard item.cost == best[item.state] else { continue }
        let edgeID = item.state / 2
        let forward = item.state % 2 == 0
        let edge = graph.edge(at: edgeID)
        let head = forward ? edge.nodeB : edge.nodeA
        if head == target { return item.cost }
        let arrival = graph.arrivalBearing(edge: edgeID, forward: forward)
        let node = graph.node(at: head)
        for index in node.firstAdjacency..<(node.firstAdjacency + node.adjacencyCount) {
            let next = graph.edge(at: graph.adjacency(at: index).edgeID)
            for nextForward in directions(edge: next, at: head) {
                guard let cost = baseCost(next, forward: nextForward) else { continue }
                let turn = profile.turnPenalty(arrivalBearing: arrival,
                                               departureBearing: graph.departureBearing(edge: next.id, forward: nextForward))
                let total = item.cost + cost + turn
                let state = 2 * next.id + (nextForward ? 0 : 1)
                if total < best[state] ?? .infinity {
                    best[state] = total
                    push(Item(cost: total, state: state))
                }
            }
        }
    }
    return nil
}

// MARK: - Province polygon (containment)

struct ProvincePolygon {
    /// polygons -> rings -> (lon, lat)
    let polygons: [[[(Double, Double)]]]

    /// The control polygon stored in the pack (rings are implicitly closed there; the closing point is
    /// appended here so the segment tests see every edge). This test-side implementation of point-in-polygon
    /// and boundary distance is independent of `ProvinceBoundary`, so it is a valid reference for it.
    init(packControl: [[[GeoPoint]]]) {
        polygons = packControl.map { polygon in
            polygon.map { ring in
                var points = ring.map { ($0.longitude, $0.latitude) }
                if let first = points.first, let last = points.last, first != last { points.append(first) }
                return points
            }
        }
    }

    func contains(_ p: GeoPoint) -> Bool {
        for polygon in polygons {
            var inside = false
            for ring in polygon where ring.count > 2 {
                var j = ring.count - 1
                for i in 0..<ring.count {
                    let (xi, yi) = ring[i], (xj, yj) = ring[j]
                    if (yi > p.latitude) != (yj > p.latitude),
                       p.longitude < (xj - xi) * (p.latitude - yi) / (yj - yi) + xi {
                        inside.toggle()
                    }
                    j = i
                }
            }
            if inside { return true }
        }
        return false
    }

    /// Distance from `p` to the nearest boundary segment (local equirectangular).
    func boundaryDistanceMeters(_ p: GeoPoint) -> Double {
        let k = cos(p.latitude * .pi / 180) * 111_320.0
        var best = Double.infinity
        for polygon in polygons {
            for ring in polygon where ring.count > 1 {
                for i in 1..<ring.count {
                    let ax = (ring[i - 1].0 - p.longitude) * k, ay = (ring[i - 1].1 - p.latitude) * 110_574.0
                    let bx = (ring[i].0 - p.longitude) * k, by = (ring[i].1 - p.latitude) * 110_574.0
                    let dx = bx - ax, dy = by - ay
                    let len2 = dx * dx + dy * dy
                    let t = len2 > 0 ? max(0, min(1, -(ax * dx + ay * dy) / len2)) : 0
                    let x = ax + t * dx, y = ay + t * dy
                    best = min(best, (x * x + y * y).squareRoot())
                }
            }
        }
        return best
    }
}

/// The province's control polygon, read from the pack itself (no files outside `OppenGPX/Resources/Routing`).
func controlPolygon(for graph: RoutingGraph) throws -> ProvincePolygon {
    guard let boundary = try graph.readBoundary() else { fail("pack has no boundary section") }
    return ProvincePolygon(packControl: boundary.control)
}

// MARK: - Route validation helpers

func validateRoute(_ route: Route, from start: Int, to target: Int, router: Router, profile: RoutingProfile,
                   polygon: ProvincePolygon?, label: String) {
    let graph = router.graph
    expect(route.startNode == start, "\(label): route starts at \(route.startNode), expected \(start)")
    expect(route.endNode == target, "\(label): route ends at \(route.endNode), expected \(target)")
    expect(route.nodes.count == route.edges.count + 1, "\(label): node/edge count mismatch")
    var length = 0.0
    for (index, step) in route.edges.enumerated() {
        let edge = graph.edge(at: step.edgeID)
        let from = step.forward ? edge.nodeA : edge.nodeB
        let to = step.forward ? edge.nodeB : edge.nodeA
        expect(from == route.nodes[index] && to == route.nodes[index + 1],
               "\(label): edge \(index) does not join nodes \(route.nodes[index]) -> \(route.nodes[index + 1])")
        expect(profile.canTraverse(flags: edge.flags, forward: step.forward),
               "\(label): edge \(step.edgeID) not traversable in that direction")
        if profile.kind == .bicycle {
            expect(!edge.hasSteps && edge.highwayClass != .steps, "\(label): bicycle route uses steps")
            if edge.isOneway && !step.forward {
                expect(edge.hasOnewayBicycleException, "\(label): bicycle route violates oneway on edge \(step.edgeID)")
            }
        }
        length += edge.lengthMeters
    }
    expect(abs(length - route.lengthMeters) <= 1e-6 * max(1, length), "\(label): length mismatch")
    if let recomputed = router.pathCost(route.edges, profile: profile) {
        expect(abs(recomputed - route.cost) <= 1e-9 * max(1, route.cost),
               "\(label): pathCost \(recomputed) != route cost \(route.cost)")
    } else {
        fail("\(label): pathCost rejected the route")
    }
    // Geometry continuity: endpoints match, no duplicated joints.
    let startCoordinate = graph.coordinate(at: start)
    let endCoordinate = graph.coordinate(at: target)
    expect(route.points.first == startCoordinate && route.points.last == endCoordinate,
           "\(label): polyline endpoints do not match start/target nodes")
    let expectedPoints = route.edges.reduce(1) { $0 + graph.edge(at: $1.edgeID).geometryCount + 1 }
    expect(route.points.count == expectedPoints, "\(label): \(route.points.count) points, expected \(expectedPoints)")
    if let polygon {
        for point in route.points where !polygon.contains(point) {
            let distance = polygon.boundaryDistanceMeters(point)
            expect(distance <= 1.0, "\(label): point \(point) is \(distance) m outside the province")
        }
    }
}

func randomNode(graph: RoutingGraph, component: UInt16?, rng: inout SplitMix64) -> Int {
    while true {
        let id = Int.random(in: 0..<graph.nodeCount, using: &rng)
        if component == nil || graph.componentID(ofNode: id) == component { return id }
    }
}

/// A random node pair in the same component with straight-line distance in `range`.
func randomPair(graph: RoutingGraph, component: UInt16?, range: ClosedRange<Double>,
                rng: inout SplitMix64) -> (Int, Int)? {
    for _ in 0..<200 {
        let start = randomNode(graph: graph, component: component, rng: &rng)
        let startPoint = graph.coordinate(at: start)
        let distance = Double.random(in: range, using: &rng)
        let bearing = Double.random(in: 0..<(2 * .pi), using: &rng)
        let target = GeoPoint(
            latitude: startPoint.latitude + distance * cos(bearing) / 111_195.0,
            longitude: startPoint.longitude + distance * sin(bearing) / (111_195.0 * cos(startPoint.latitude * .pi / 180)))
        guard let snapped = graph.nearestNode(to: target, inComponent: graph.componentID(ofNode: start)) else { continue }
        let actual = GeoMath.haversineMeters(startPoint, graph.coordinate(at: snapped.nodeID))
        if range.contains(actual) { return (start, snapped.nodeID) }
    }
    return nil
}

// MARK: - Per-province smoke test (called from the main loop)

func runRouterSmokeTest(graph: RoutingGraph, entry: ProvinceManifestEntry, routingDirectory: URL) throws {
    let router = Router(graph: graph)
    let workspace = router.makeWorkspace()
    let polygon = try controlPolygon(for: graph)
    var rng = SplitMix64(seed: 0x5EED_0000 ^ UInt64(entry.plate))
    var routes = 0
    var unreachable = 0
    for profile in [RoutingProfile.foot, .bicycle] {
        for _ in 0..<3 {
            guard let (start, target) = randomPair(graph: graph, component: 0, range: 500...3_000, rng: &rng) else {
                continue
            }
            switch router.findRoute(from: start, to: target, profile: profile, workspace: workspace) {
            case let .success(route):
                validateRoute(route, from: start, to: target, router: router, profile: profile,
                              polygon: polygon, label: "\(entry.code) \(profile.kind)")
                routes += 1
            case .failure(.unreachable):
                unreachable += 1    // possible for bicycle (access/oneway)
            case let .failure(reason):
                fail("\(entry.code) \(profile.kind) smoke route failed: \(reason)")
            }
        }
    }
    expect(routes > 0, "\(entry.code) no smoke routes found")
    print("PASS router smoke: \(routes) routes valid (continuity, containment, cost), \(unreachable) unreachable")
}

// MARK: - Main router tests

func runRouterTests(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry], routingDirectory: URL,
                    quick: Bool = false) throws {
    print("--- Router ---")

    // Profile constants and turn model.
    for profile in [RoutingProfile.foot, .bicycle] {
        expect(profile.turnPenalty(angleDegrees: 0) == 0, "\(profile.kind): straight must be free")
        expect(profile.turnPenalty(angleDegrees: profile.straightAngleDegrees) == 0, "\(profile.kind): slight turn must be free")
        expect(profile.turnPenalty(angleDegrees: 180) == profile.uTurnPenaltyMeters, "\(profile.kind): U-turn penalty")
        expect(profile.turnPenalty(angleDegrees: .nan) == 0, "\(profile.kind): undefined angle must be free")
        var previous = 0.0
        for degrees in 0...180 {
            let value = profile.turnPenalty(angleDegrees: Double(degrees))
            expect(value >= previous, "\(profile.kind): turn penalty not monotonic at \(degrees)")
            previous = value
        }
        expect(profile.uTurnPenaltyMeters > 5 * profile.maxTurnPenaltyMeters, "\(profile.kind): U-turn must dominate")
        // Admissibility: the heuristic multiplier is the minimum over allowed values.
        for highway in OGPXFormat.HighwayClass.allCases {
            for surface in OGPXFormat.SurfaceClass.allCases {
                let m = profile.costMultiplier(highway: highway, surface: surface)
                expect(m >= profile.minimumCostMultiplier, "\(profile.kind): multiplier below heuristic minimum")
            }
        }
    }
    expect(RoutingProfile.turnAngle(arrivalBearing: 10, departureBearing: 10) == 0, "turn angle straight")
    expect(RoutingProfile.turnAngle(arrivalBearing: 170, departureBearing: -170) == 20, "turn angle wraps")
    expect(RoutingProfile.turnAngle(arrivalBearing: 0, departureBearing: 180) == 180, "turn angle reversal")
    expect(RoutingProfile.turnAngle(arrivalBearing: 90, departureBearing: 0) == 90, "turn angle left")
    expect(RoutingProfile.bicycle.costMultiplier(highway: .steps, surface: .asphalt) == .infinity, "bicycle steps forbidden")
    expect(RoutingProfile.foot.minimumCostMultiplier == 0.85, "foot heuristic multiplier")
    expect(RoutingProfile.bicycle.minimumCostMultiplier == 0.80, "bicycle heuristic multiplier")
    let footOnly = OGPXFormat.EdgeFlag.foot
    let onewayBike = OGPXFormat.EdgeFlag.bicycle | OGPXFormat.EdgeFlag.oneway | OGPXFormat.EdgeFlag.foot
    expect(RoutingProfile.foot.canTraverse(flags: onewayBike, forward: false), "foot ignores oneway")
    expect(!RoutingProfile.bicycle.canTraverse(flags: onewayBike, forward: false), "bicycle obeys oneway")
    expect(RoutingProfile.bicycle.canTraverse(flags: onewayBike | OGPXFormat.EdgeFlag.onewayBicycleException, forward: false),
           "bicycle oneway exception")
    expect(!RoutingProfile.bicycle.canTraverse(flags: footOnly, forward: true), "bicycle needs bicycle flag")
    expect(!RoutingProfile.bicycle.canTraverse(flags: OGPXFormat.EdgeFlag.bicycle | OGPXFormat.EdgeFlag.steps, forward: true),
           "bicycle steps flag forbidden")
    expect(RoutingActivity.running.profile == .foot && RoutingActivity.walking.profile == .foot
           && RoutingActivity.cycling.profile == .bicycle, "activity mapping")
    print("PASS profiles: turn model, multipliers >= heuristic minimum, access rules")

    // A* == reference Dijkstra on random pairs (small and large distances).
    var compared = 0
    var maxRelativeDifference = 0.0
    for code in quick ? ["TR-39", "TR-12"] : ["TR-39", "TR-06", "TR-34", "TR-12"] {
        guard let entry = provinces.first(where: { $0.code == code }) else { fail("\(code) missing") }
        let graph = try store.loadGraph(for: code)
        let router = Router(graph: graph)
        let workspace = router.makeWorkspace()
        let polygon = try controlPolygon(for: graph)
        var rng = SplitMix64(seed: 0xA57A_0000 ^ UInt64(entry.plate))
        var provinceCompared = 0
        let ranges: [(ClosedRange<Double>, Int)] = [(200...2_000, 5), (5_000...20_000, 2)]
        for profile in [RoutingProfile.foot, .bicycle] {
            for (range, count) in ranges {
                for _ in 0..<count {
                    let component: UInt16? = code == "TR-12" ? nil : 0
                    guard let (start, target) = randomPair(graph: graph, component: component, range: range, rng: &rng) else {
                        continue
                    }
                    let reference = referenceDijkstraCost(graph: graph, from: start, to: target, profile: profile)
                    let result = router.findRoute(from: start, to: target, profile: profile, workspace: workspace)
                    switch (result, reference) {
                    case let (.success(route), .some(expected)):
                        let difference = abs(route.cost - expected) / max(1, expected)
                        maxRelativeDifference = max(maxRelativeDifference, difference)
                        expect(difference <= 1e-9, "\(code) \(profile.kind): A* \(route.cost) != Dijkstra \(expected)")
                        validateRoute(route, from: start, to: target, router: router, profile: profile,
                                      polygon: polygon, label: "\(code) \(profile.kind) A*")
                    case (.failure(.unreachable), .none):
                        break
                    default:
                        fail("\(code) \(profile.kind): A* \(result) vs Dijkstra \(String(describing: reference))")
                    }
                    provinceCompared += 1
                }
            }
        }
        expect(provinceCompared >= 10, "\(code): too few comparable pairs (\(provinceCompared))")
        compared += provinceCompared
        print("PASS A* == Dijkstra: \(code) \(provinceCompared) pairs (foot + bicycle, 0.2-2 km and 5-20 km)")
    }
    print(String(format: "PASS heuristic admissible: %d pairs, max relative cost difference %.2e", compared, maxRelativeDifference))

    // Rules on real edges (Istanbul).
    let istanbul = try store.loadGraph(for: "TR-34")
    let router = Router(graph: istanbul)
    let workspace = router.makeWorkspace()
    func directCost(_ edgeID: Int, forward: Bool, _ profile: RoutingProfile) -> Double? {
        router.pathCost([RouteEdge(edgeID: edgeID, forward: forward)], profile: profile)
    }
    func firstEdge(_ predicate: (RoutingEdge) -> Bool) -> RoutingEdge? {
        for id in 0..<istanbul.edgeCount {
            let edge = istanbul.edge(at: id)
            if edge.nodeA != edge.nodeB && predicate(edge) { return edge }
        }
        return nil
    }

    // Oneway: bicycle may not use it backwards; foot may.
    guard let oneway = firstEdge({ $0.isOneway && $0.allowsBicycle && $0.allowsFoot && !$0.hasOnewayBicycleException
                                   && !$0.hasSteps && $0.lengthMeters > 20 }) else { fail("no oneway edge") }
    expect(!istanbul.canTraverse(edgeID: oneway.id, from: oneway.nodeB, profile: .bicycle), "canTraverse oneway (bicycle)")
    expect(istanbul.canTraverse(edgeID: oneway.id, from: oneway.nodeB, profile: .foot), "canTraverse oneway (foot)")
    expect(directCost(oneway.id, forward: false, .bicycle) == nil, "pathCost must reject backward oneway for bicycle")
    if let bikeBack = router.route(from: oneway.nodeB, to: oneway.nodeA, profile: .bicycle, workspace: workspace) {
        expect(!bikeBack.edges.contains(RouteEdge(edgeID: oneway.id, forward: false)), "bicycle used oneway backwards")
    }
    guard let footBack = router.route(from: oneway.nodeB, to: oneway.nodeA, profile: .foot, workspace: workspace),
          let footDirect = directCost(oneway.id, forward: false, .foot) else { fail("foot route against oneway failed") }
    expect(footBack.cost <= footDirect + 1e-9, "foot must be able to walk against oneway")
    print("PASS oneway: bicycle blocked against edge \(oneway.id), foot allowed (cost \(Int(footBack.cost)) <= \(Int(footDirect)))")

    // Bicycle oneway exception.
    if let exception = firstEdge({ $0.isOneway && $0.allowsBicycle && $0.hasOnewayBicycleException && !$0.hasSteps }) {
        guard let back = router.route(from: exception.nodeB, to: exception.nodeA, profile: .bicycle, workspace: workspace),
              let direct = directCost(exception.id, forward: false, .bicycle) else { fail("exception edge not routable") }
        expect(back.cost <= direct + 1e-9, "bicycle exception edge not usable backwards")
        print("PASS oneway bicycle exception: edge \(exception.id) usable backwards")
    } else {
        print("SKIP oneway bicycle exception: no such edge in TR-34")
    }

    // Steps: foot may use, bicycle never.
    guard let steps = firstEdge({ $0.hasSteps && $0.allowsFoot && $0.lengthMeters > 5 }) else { fail("no steps edge") }
    expect(directCost(steps.id, forward: true, .bicycle) == nil, "bicycle may not use steps")
    guard let footSteps = router.route(from: steps.nodeA, to: steps.nodeB, profile: .foot, workspace: workspace),
          let stepsDirect = directCost(steps.id, forward: true, .foot) else { fail("foot steps route failed") }
    expect(footSteps.cost <= stepsDirect + 1e-9, "foot route should be able to use steps")
    if let bikeSteps = router.route(from: steps.nodeA, to: steps.nodeB, profile: .bicycle, workspace: workspace) {
        expect(!bikeSteps.edges.contains { istanbul.edge(at: $0.edgeID).hasSteps }, "bicycle route used steps")
    }
    print("PASS steps: foot allowed, bicycle forbidden (edge \(steps.id))")

    // U-turn penalty: reversing on the same edge costs the U-turn penalty.
    guard let reversible = firstEdge({ $0.allowsFoot && $0.lengthMeters > 10 }),
          let single = directCost(reversible.id, forward: true, .foot),
          let back = directCost(reversible.id, forward: false, .foot),
          let uTurnPath = router.pathCost([RouteEdge(edgeID: reversible.id, forward: true),
                                           RouteEdge(edgeID: reversible.id, forward: false)], profile: .foot) else {
        fail("U-turn path not evaluable")
    }
    expect(abs(uTurnPath - (single + back + RoutingProfile.foot.uTurnPenaltyMeters)) < 1e-9, "U-turn penalty not charged")
    print("PASS U-turn: penalty \(RoutingProfile.foot.uTurnPenaltyMeters) m charged on reversal")

    // Different components -> nil with reason (Europe vs Asia).
    var componentRng = SplitMix64(seed: 34)
    let europe = randomNode(graph: istanbul, component: 0, rng: &componentRng)
    let asia = randomNode(graph: istanbul, component: 1, rng: &componentRng)
    expect(router.route(from: europe, to: asia, profile: .foot, workspace: workspace) == nil, "cross-component route")
    expect(router.findRoute(from: europe, to: asia, profile: .foot, workspace: workspace)
           == .failure(.differentComponents(from: 0, to: 1)), "cross-component reason")
    print("PASS components: different components -> nil (.differentComponents)")

    // Invalid input, trivial route, limits.
    expect(router.findRoute(from: -1, to: europe, profile: .foot) == .failure(.invalidNode(-1)), "invalid start")
    expect(router.findRoute(from: europe, to: istanbul.nodeCount, profile: .foot)
           == .failure(.invalidNode(istanbul.nodeCount)), "invalid target")
    if case let .success(trivial) = router.findRoute(from: europe, to: europe, profile: .foot, workspace: workspace) {
        expect(trivial.edges.isEmpty && trivial.cost == 0 && trivial.points.count == 1, "trivial route")
    } else { fail("trivial route failed") }
    var limitRng = SplitMix64(seed: 77)
    guard let (farStart, farTarget) = randomPair(graph: istanbul, component: 0, range: 8_000...12_000, rng: &limitRng) else {
        fail("no far pair")
    }
    expect(router.findRoute(from: farStart, to: farTarget, profile: .foot,
                            limits: RoutingLimits(maxExpandedNodes: 100), workspace: workspace)
           == .failure(.expansionLimitReached(expanded: 100)), "expansion limit")
    expect(router.findRoute(from: farStart, to: farTarget, profile: .foot,
                            limits: RoutingLimits(maxCost: 1_000), workspace: workspace)
           == .failure(.costLimitReached(maxCost: 1_000)), "cost limit")
    print("PASS limits: invalid nodes, trivial route, maxExpandedNodes, maxCost")

    // routeThrough concatenates legs; point-based routing snaps into one component.
    var waypointRng = SplitMix64(seed: 99)
    guard let (w0, w1) = randomPair(graph: istanbul, component: 0, range: 1_000...2_000, rng: &waypointRng),
          let (_, w2) = randomPair(graph: istanbul, component: 0, range: 1_000...2_000, rng: &waypointRng) else {
        fail("no waypoints")
    }
    guard let legA = router.route(from: w0, to: w1, profile: .foot, workspace: workspace),
          let legB = router.route(from: w1, to: w2, profile: .foot, workspace: workspace),
          let through = router.routeThrough(waypoints: [w0, w1, w2], profile: .foot, workspace: workspace) else {
        fail("routeThrough failed")
    }
    expect(through.edges == legA.edges + legB.edges, "routeThrough edges")
    expect(abs(through.cost - (legA.cost + legB.cost)) < 1e-9, "routeThrough cost")
    expect(through.points.count == legA.points.count + legB.points.count - 1, "routeThrough points")
    expect(through.nodes.first == w0 && through.nodes.last == w2, "routeThrough endpoints")
    expect(router.findRoute(through: [w0], profile: .foot) == .failure(.notEnoughWaypoints), "single waypoint")
    expect(router.findRoute(through: [w0, asia], profile: .foot, workspace: workspace)
           == .failure(.leg(index: 0, reason: .differentComponents(from: 0, to: 1))), "leg failure reason")
    let p0 = istanbul.coordinate(at: w0), p2 = istanbul.coordinate(at: w2)
    if case let .success(pointRoute) = router.findRoute(fromPoint: GeoPoint(latitude: p0.latitude + 1e-4, longitude: p0.longitude),
                                                        toPoint: p2, profile: .foot, workspace: workspace) {
        expect(istanbul.componentID(ofNode: pointRoute.startNode) == istanbul.componentID(ofNode: pointRoute.endNode),
               "point route endpoints in one component")
    } else { fail("point-based route failed") }
    expect(router.findRoute(fromPoint: GeoPoint(latitude: 41.0, longitude: 20.0), toPoint: p2, profile: .foot,
                            maxSnapDistanceMeters: 100) == .failure(.snapFailed(GeoPoint(latitude: 41.0, longitude: 20.0))),
           "snap failure")
    print("PASS routeThrough and point snapping")

    // Concurrency: independent workspaces on parallel tasks give identical results.
    var concurrencyRng = SplitMix64(seed: 2026)
    var pairs: [(Int, Int)] = []
    while pairs.count < 16, let pair = randomPair(graph: istanbul, component: 0, range: 1_000...5_000, rng: &concurrencyRng) {
        pairs.append(pair)
    }
    let sequential = pairs.map { router.route(from: $0.0, to: $0.1, profile: .foot, workspace: workspace)?.cost }
    let frozenPairs = pairs
    let box = ResultBox(count: frozenPairs.count)
    DispatchQueue.concurrentPerform(iterations: frozenPairs.count) { index in
        let local = router.makeWorkspace()     // one workspace per task
        let cost = router.route(from: frozenPairs[index].0, to: frozenPairs[index].1, profile: .foot,
                                workspace: local)?.cost
        box.set(index, cost)
    }
    expect(box.values == sequential, "parallel searches differ from sequential")
    print("PASS concurrency: \(pairs.count) parallel searches with own workspaces match sequential results")
}



/// Lock-protected result slots for the concurrency test.
final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Double?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: Double?) { lock.lock(); storage[index] = value; lock.unlock() }
    var values: [Double?] { lock.lock(); defer { lock.unlock() }; return storage }
}

// MARK: - Display geometry and display layer

/// Distance in metres from `p` to the segment `a`-`b` (local equirectangular plane, fine for the short distances here).
private func distanceToSegment(_ p: GeoPoint, _ a: GeoPoint, _ b: GeoPoint, metersPerDegreeLongitude: Double) -> Double {
    let metersPerDegreeLatitude = 110_574.0
    let ax = (a.longitude - p.longitude) * metersPerDegreeLongitude, ay = (a.latitude - p.latitude) * metersPerDegreeLatitude
    let bx = (b.longitude - p.longitude) * metersPerDegreeLongitude, by = (b.latitude - p.latitude) * metersPerDegreeLatitude
    let dx = bx - ax, dy = by - ay
    let length2 = dx * dx + dy * dy
    let t = length2 > 0 ? max(0, min(1, -(ax * dx + ay * dy) / length2)) : 0
    return ((ax + t * dx) * (ax + t * dx) + (ay + t * dy) * (ay + t * dy)).squareRoot()
}

/// A copy of `graph`'s pack without the display sections (flags and fields cleared, the file ends where they began).
func packWithoutDisplaySections(_ graph: RoutingGraph) -> Data {
    let h = graph.header
    var data = Data(graph.data.prefix(h.displayGeometryOffset))
    func store<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        data.withUnsafeMutableBytes { $0.storeBytes(of: value.littleEndian, toByteOffset: offset, as: T.self) }
    }
    store(h.flags & ~(OGPXFormat.HeaderFlag.displayGeometry | OGPXFormat.HeaderFlag.displayLayer), at: OGPXFormat.HeaderOffset.flags)
    for offset in [OGPXFormat.HeaderOffset.displayGeometryByteCount, OGPXFormat.HeaderOffset.displayLayerByteCount] { store(UInt32(0), at: offset) }
    for offset in [OGPXFormat.HeaderOffset.displayGeometryOffset, OGPXFormat.HeaderOffset.displayLayerOffset] { store(UInt64(0), at: offset) }
    return data
}

func runDisplayGeometryTests(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry], quick: Bool) throws {
    var totals = (provinces: 0, edges: 0, vertices: 0, layerLines: 0, routingMeters: 0.0, displayMeters: 0.0, worstMeters: 0.0)
    for entry in provinces where !quick || quickProvinceCodes.contains(entry.code) {
        let graph = try store.loadGraph(for: entry.code)
        let h = graph.header
        expect(graph.hasDisplayGeometry && graph.hasDisplayLayer && h.formatVersion == 6 && h.headerSize == 128, "\(entry.code): a pack with both display sections")
        let metersPerDegreeLongitude = 111_320 * cos(graph.bounds.center.latitude * .pi / 180)
        var routingMeters = 0.0, displayMeters = 0.0, worst = 0.0, flatDisplay = 0
        // Quick: every edge of the small provinces; the full suite checks all of them too (about 0.4 s for Istanbul).
        for edge in 0..<graph.edgeCount {
            let routing = graph.geometry(forEdge: edge), display = graph.displayGeometry(forEdge: edge)
            expect(display.count >= 2 && display.first == routing.first && display.last == routing.last, "\(entry.code) edge \(edge): the display line starts and ends at the edge's nodes")
            if display.count == 2 { flatDisplay += 1 }
            for point in display.dropFirst().dropLast() {
                // Interior vertices lie on the 4e-6 degree grid.
                let lat = point.latitude * OGPXFormat.displayGridScale, lon = point.longitude * OGPXFormat.displayGridScale
                expect(abs(lat - lat.rounded()) < 1e-6 && abs(lon - lon.rounded()) < 1e-6, "\(entry.code) edge \(edge): display vertex off the 4e-6 grid")
                // And within the routing tolerance (25 m) of the routing polyline, plus the grid's rounding.
                var nearest = Double.infinity
                for (a, b) in zip(routing, routing.dropFirst()) { nearest = min(nearest, distanceToSegment(point, a, b, metersPerDegreeLongitude: metersPerDegreeLongitude)) }
                worst = max(worst, nearest)
                expect(nearest <= 25.6, "\(entry.code) edge \(edge): display vertex \(nearest) m from the routing geometry")
            }
            let reversed = { () -> [GeoPoint] in var points: [GeoPoint] = []; graph.appendDisplayGeometry(ofEdge: edge, forward: false, skipFirst: false, to: &points); return points }()
            expect(reversed == display.reversed(), "\(entry.code) edge \(edge): travelling backwards gives the reversed line")
            if edge % 97 == 0 {
                var joined: [GeoPoint] = [display[0]]
                graph.appendDisplayGeometry(ofEdge: edge, forward: true, skipFirst: true, to: &joined)
                expect(joined == display, "\(entry.code) edge \(edge): skipFirst drops exactly the first vertex")
            }
            for (a, b) in zip(routing, routing.dropFirst()) { routingMeters += GeoMath.haversineMeters(a, b) }
            for (a, b) in zip(display, display.dropFirst()) { displayMeters += GeoMath.haversineMeters(a, b) }
        }
        // The display line is the finer simplification of the same road: a little longer, never much (the whole province).
        expect(displayMeters >= routingMeters * 0.999 && displayMeters <= routingMeters * 1.06,
               "\(entry.code): display length / routing length = \(displayMeters / routingMeters)")
        expect(flatDisplay < graph.edgeCount, "\(entry.code): not every display line is flat")

        // The display layer.
        let outlinePoints = try graph.readBoundary()?.control.flatMap { $0.flatMap { $0 } } ?? []
        guard let outline = outlinePoints.isEmpty ? nil : GeoBounds(minLatitude: outlinePoints.map(\.latitude).min()!, minLongitude: outlinePoints.map(\.longitude).min()!,
                                                                     maxLatitude: outlinePoints.map(\.latitude).max()!, maxLongitude: outlinePoints.map(\.longitude).max()!)
        else { fail("\(entry.code): no province outline") }
        var groups = [DisplayLayerGroup: Int]()
        var layerVertices = 0
        for line in 0..<graph.displayLayerCount {
            var points: [GeoPoint] = []
            graph.appendDisplayLayerGeometry(at: line, to: &points)
            layerVertices += points.count
            expect(points.count >= 2, "\(entry.code) layer line \(line): fewer than two vertices")
            groups[graph.displayLayerGroup(at: line), default: 0] += 1
            expect(graph.displayLayerHighwayClass(at: line) != .unknown, "\(entry.code) layer line \(line): no highway class")
            for point in points {
                let lat = point.latitude * OGPXFormat.displayGridScale, lon = point.longitude * OGPXFormat.displayGridScale
                expect(abs(lat - lat.rounded()) < 1e-6 && abs(lon - lon.rounded()) < 1e-6, "\(entry.code) layer line \(line): vertex off the 4e-6 grid")
                // Inside the province outline's bounding box (the layer also holds dropped components, which can lie beyond the routing graph's own bounds).
                expect(point.latitude >= outline.minLatitude - 1e-4 && point.latitude <= outline.maxLatitude + 1e-4
                       && point.longitude >= outline.minLongitude - 1e-4 && point.longitude <= outline.maxLongitude + 1e-4, "\(entry.code) layer line \(line): vertex outside the province")
            }
        }
        expect(groups[.motorway, default: 0] > 0 || entry.code != "TR-39", "\(entry.code): motorway/trunk polylines present")
        expect(groups[.dropped, default: 0] > 0 || entry.code != "TR-39", "\(entry.code): dropped-component polylines present")
        // Motorway and trunk polylines are only in the layer: no routing edge is of those classes.
        for edge in stride(from: 0, to: graph.edgeCount, by: 7) {
            let highway = graph.edge(at: edge).highwayClass
            expect(highway != .motorway && highway != .trunk, "\(entry.code) edge \(edge): the routing graph holds no motorway or trunk")
        }
        totals.provinces += 1; totals.edges += graph.edgeCount; totals.vertices += layerVertices; totals.layerLines += graph.displayLayerCount
        totals.routingMeters += routingMeters; totals.displayMeters += displayMeters; totals.worstMeters = max(totals.worstMeters, worst)
    }

    // Without the display sections (a pack written with --display-meters 0) everything falls back to the routing geometry.
    let kirklareli = try store.loadGraph(for: "TR-39")
    let bare = try RoutingGraph.load(data: packWithoutDisplaySections(kirklareli))
    expect(!bare.hasDisplayGeometry && !bare.hasDisplayLayer && bare.displayLayerCount == 0, "a pack without display sections reports none")
    for edge in stride(from: 0, to: bare.edgeCount, by: 331) { expect(bare.displayGeometry(forEdge: edge) == bare.geometry(forEdge: edge), "without the section the display line is the routing geometry") }
    let bareIndex = RoadMapIndex(graph: bare, plane: MapPlane(origin: bare.bounds.center))
    expect(bareIndex.featureCount == bare.edgeCount, "the road index of a pack without a layer holds only its edges")

    // Malformed display sections are rejected when the pack loads, or (damage inside a section) make the graph fall back, never trap.
    let original = kirklareli.data
    let h = kirklareli.header
    func mutated(_ change: (inout Data) -> Void) -> Data { var copy = original; change(&copy); return copy }
    func store32(_ value: UInt32, at offset: Int) -> (inout Data) -> Void { { $0.withUnsafeMutableBytes { $0.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt32.self) } } }
    func store64(_ value: UInt64, at offset: Int) -> (inout Data) -> Void { { $0.withUnsafeMutableBytes { $0.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt64.self) } } }
    func expectLoadFails(_ data: Data, _ label: String) {
        do { _ = try RoutingGraph.load(data: data); fail("\(label) must be rejected") } catch {}
    }
    expectLoadFails(mutated(store32(UInt32(h.displayGeometryByteCount + 3), at: OGPXFormat.HeaderOffset.displayGeometryByteCount)), "wrong display geometry byte count")
    expectLoadFails(mutated(store64(UInt64(h.displayGeometryOffset + 1), at: OGPXFormat.HeaderOffset.displayGeometryOffset)), "wrong display geometry offset")
    expectLoadFails(mutated(store64(UInt64(h.displayLayerOffset - 1), at: OGPXFormat.HeaderOffset.displayLayerOffset)), "wrong display layer offset")
    expectLoadFails(mutated(store32(0, at: OGPXFormat.HeaderOffset.displayLayerByteCount)), "layer flag set but byte count zero")
    expectLoadFails(mutated { $0.removeLast(3) }, "truncated display layer")
    expectLoadFails(mutated { $0.append(0) }, "trailing byte after the display layer")
    expectLoadFails(mutated { $0.withUnsafeMutableBytes { $0.storeBytes(of: (h.flags & ~OGPXFormat.HeaderFlag.displayLayer).littleEndian, toByteOffset: OGPXFormat.HeaderOffset.flags, as: UInt16.self) } }, "layer bytes without the layer flag")
    expectLoadFails(mutated { $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt16(5).littleEndian, toByteOffset: OGPXFormat.HeaderOffset.formatVersion, as: UInt16.self) } }, "an older format version (only the current one is accepted)")
    // Damage inside the sections: the block index of the first edges points nowhere / a layer record claims a million vertices.
    let badIndex = try RoutingGraph.load(data: mutated(store32(0xFFFF_FFF0, at: h.displayGeometryOffset + 4)))
    for edge in stride(from: 0, to: badIndex.edgeCount, by: 997) { expect(badIndex.displayGeometry(forEdge: edge) == badIndex.geometry(forEdge: edge), "a damaged display geometry section falls back to the routing geometry") }
    let badLayer = try RoutingGraph.load(data: mutated { $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt8(0xFF).littleEndian, toByteOffset: h.displayLayerOffset + OGPXFormat.displayLayerHeaderSize + 1, as: UInt8.self) } })
    // The byte after the first record's info byte is its vertex count: 0xFF continues into the next byte, so the scan fails or the record changes; the layer must then read as empty.
    expect(badLayer.displayLayerCount == 0 || badLayer.displayLayerCount == kirklareli.displayLayerCount, "a damaged layer reads as empty (or, if the scan still holds, with its count)")
    let truncatedLayer = try RoutingGraph.load(data: mutated { $0.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(0x7FFF_FFFF).littleEndian, toByteOffset: h.displayLayerOffset, as: UInt32.self) } })
    expect(truncatedLayer.displayLayerCount == 0 && truncatedLayer.hasDisplayLayer, "a layer whose polyline count is impossible reads as empty")
    var emptyOut: [GeoPoint] = []
    truncatedLayer.appendDisplayLayerGeometry(at: 0, to: &emptyOut)
    expect(emptyOut.isEmpty, "nothing is read from a damaged layer")
    print(String(format: "PASS display geometry: %d provinces, %d edges (every display line starts and ends at its nodes, vertices on the 4e-6 grid, within 25 m of the routing line: worst %.2f m; display / routing length %.4f), %d layer polylines (%d vertices); no-section fallback, malformed sections rejected, damage falls back",
                 totals.provinces, totals.edges, totals.worstMeters, totals.displayMeters / max(totals.routingMeters, 1), totals.layerLines, totals.vertices))
}
