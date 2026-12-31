import Foundation

/// Parameters of the routing stage.
public struct ShapeRoutingConfig: Sendable, Equatable {
    /// One waypoint per this much path length, clamped to the limits below
    /// (stroke ends and connector ends are always waypoints).
    public var waypointSpacingMeters = 250.0
    public var minimumWaypoints = 12
    public var maximumWaypoints = 48
    /// Per leg: `maxCost = factor × straight-line distance + slack` (cost units
    /// are metres × profile multipliers).
    public var legCostFactor = 8.0
    public var legCostSlackMeters = 800.0
    /// Waypoints snap within `factor × alignment snap radius`.
    public var snapRadiusFactor = 2.0
    /// Waypoints choose among nearby roads by distance + `weight × snap radius ×
    /// |sin Δθ|` (like the alignment score), so a cross street never wins over
    /// the road the shape follows.
    public var orientationWeight = 0.25
    /// The end node "ahead" of a sample may be at most `factor × waypoint
    /// spacing` (at least `minimumAheadMeters`) away, otherwise the nearest node is used.
    public var maxAheadSpacingFactor = 1.5
    public var minimumAheadMeters = 200.0
    /// Rounds of "route, find spurs, move or skip the causing waypoint".
    public var maximumSpurRounds = 4
    /// A waypoint at a spur tip moves to the spur's base when the base is
    /// within `factor × snap radius` of the waypoint's ideal position,
    /// otherwise it is skipped.
    public var spurMoveFactor = 2.0
    /// Retry budget (expanded states) for a leg between two mandatory waypoints
    /// that failed under the cost cap.
    public var fallbackExpandedStates = 300_000
    /// Waypoints skipped because a leg could not be routed (per candidate).
    public var maximumDroppedWaypoints = 12
    /// Text only (`nil` for drawings): a candidate whose connector leg
    /// between two letters is routed absurdly far round is rejected.
    public var connectorDetourCap: ConnectorDetourCap?

    public init() {}
}

/// A connector leg is too long when it is routed more than `straightFactor` times its straight distance **and**
/// more than `excessMeters` longer than it (both must hold, so a short hop that takes a few hundred metres round
/// is never rejected, and neither is a long leg that is long only because the letters are far apart).
public struct ConnectorDetourCap: Sendable, Equatable {
    public var straightFactor: Double
    public var excessMeters: Double

    public init(straightFactor: Double, excessMeters: Double) {
        self.straightFactor = straightFactor
        self.excessMeters = excessMeters
    }

    public func exceeds(routedMeters: Double, straightMeters: Double) -> Bool {
        routedMeters > straightFactor * straightMeters && routedMeters - straightMeters > excessMeters
    }
}

/// An out-and-back run over the same edges ("spur").
struct SpurRun: Sendable, Equatable {
    /// Index into `route.nodes` of the tip (the node where the route turns around).
    let tipNodeIndex: Int
    /// Number of edges out (and the same number back).
    let depth: Int
    /// Length of the out and back edges together.
    let lengthMeters: Double
}

struct RoutedLeg: Sendable {
    /// Shape sample indices of the waypoints this leg connects.
    let fromSample: Int
    let toSample: Int
    /// A leg between two strokes (the pen was lifted): not scored against the outline.
    let isConnector: Bool
    let route: Route
    /// Straight-line distance of its waypoints.
    let straightMeters: Double
}

struct ShapeWaypoint: Sendable, Equatable {
    var sample: Int
    var node: Int
    let mandatory: Bool
    /// Where the shape wants this waypoint (placed sample position).
    let ideal: GeoPoint
    /// The nearest-node fallback was already used for this waypoint.
    var alternateTried = false
    /// An intended turn-round point of the shape (text mode): spur removal leaves it in place.
    var isTurnaround = false
}

struct RoutedShape: Sendable {
    let route: Route
    let legs: [RoutedLeg]
    let waypoints: [ShapeWaypoint]
    /// Spurs left in the final route (not removable).
    let spurs: [SpurRun]
    let uTurnCount: Int
    /// Waypoints moved or skipped to remove spurs.
    let spurFixes: Int
    let droppedWaypoints: Int
}

enum ShapeRouter {
    /// Waypoint sample indices: both ends, both ends of every connector, the
    /// intended turn-round points (text mode) and a uniform subsample of the
    /// rest. Returns indices (ascending) and the mandatory flags.
    static func waypointIndices(shape: NormalizedShape, totalLengthMeters: Double,
                                config: ShapeRoutingConfig) -> (indices: [Int], mandatory: [Bool]) {
        let count = shape.points.count
        var mandatory: Set<Int> = [0, count - 1]
        for jump in shape.jumpSegments { mandatory.insert(jump); mandatory.insert(jump + 1) }
        let target = min(max(Int((totalLengthMeters / config.waypointSpacingMeters).rounded()), config.minimumWaypoints),
                         config.maximumWaypoints)
        let step = max(1, Int((Double(count - 1) / Double(target)).rounded()))
        var all = mandatory
        for index in stride(from: 0, to: count, by: step) { all.insert(index) }
        all.formUnion(shape.turnaroundSamples)
        let indices = all.sorted()
        return (indices, indices.map { mandatory.contains($0) })
    }

    /// Snaps a sample to the road it lies on: the nearest road segment (within
    /// `radius`) is found, and the waypoint is the end node of that edge *ahead*
    /// of the sample in the shape's direction of travel (`behind` for the first
    /// sample of a stroke), so a route through the waypoints runs along that
    /// road instead of over a cross street. Falls back to the nearest node when
    /// no road segment is in reach (long rural edges) or the tangent is undefined.
    static func snapWaypoint(
        _ point: GeoPoint,
        tangent: ShapePoint?,
        behind: Bool,
        graph: RoutingGraph,
        strong: StrongComponents,
        componentID: Int32,
        radius: Double,
        orientationMeters: Double,
        maxAheadMeters: Double
    ) -> Int? {
        if let tangent,
           let road = graph.nearestRoad(to: point, strongComponents: strong, componentID: componentID, maxDistanceMeters: radius,
                                        tangentEast: tangent.x, tangentNorth: tangent.y, orientationMeters: orientationMeters) {
            let plane = LocalPlane(origin: point)
            let a = graph.edgeNodeA(road.edgeID), b = graph.edgeNodeB(road.edgeID)
            let pa = plane.point(graph.coordinate(at: a)), pb = plane.point(graph.coordinate(at: b))
            let aheadA = pa.x * tangent.x + pa.y * tangent.y
            let aheadB = pb.x * tangent.x + pb.y * tangent.y
            let chooseA = behind ? aheadA <= aheadB : aheadA >= aheadB
            let chosen = chooseA ? pa : pb
            // A node much further away than the waypoint spacing is not "next on the
            // road" but the far end of a long edge (typically at a corner): use the
            // nearest node instead.
            if chosen.distance(to: ShapePoint(x: 0, y: 0)) <= maxAheadMeters { return chooseA ? a : b }
        }
        return graph.nearestNode(to: point, strongComponents: strong, componentID: componentID,
                                 maxDistanceMeters: radius)?.nodeID
    }

    /// Replaces a waypoint's node by the plain nearest node (once per waypoint).
    /// Returns whether the node changed.
    static func useNearestNode(_ waypoint: inout ShapeWaypoint, graph: RoutingGraph, strong: StrongComponents,
                               componentID: Int32, radius: Double) -> Bool {
        guard !waypoint.alternateTried else { return false }
        waypoint.alternateTried = true
        guard let hit = graph.nearestNode(to: waypoint.ideal, strongComponents: strong, componentID: componentID,
                                          maxDistanceMeters: radius), hit.nodeID != waypoint.node else { return false }
        waypoint.node = hit.nodeID
        return true
    }

    /// Finds out-and-back runs: an edge followed by the same edge in the
    /// opposite direction, extended outward while the sequence mirrors.
    static func detectSpurs(edges: [RouteEdge], graph: RoutingGraph) -> [SpurRun] {
        var spurs: [SpurRun] = []
        var j = 1
        while j < edges.count {
            let previous = edges[j - 1], current = edges[j]
            if previous.edgeID == current.edgeID, previous.forward != current.forward,
               graph.edgeNodeA(previous.edgeID) != graph.edgeNodeB(previous.edgeID) {
                var depth = 1
                while j - 1 - depth >= 0, j + depth < edges.count,
                      edges[j + depth].edgeID == edges[j - 1 - depth].edgeID,
                      edges[j + depth].forward != edges[j - 1 - depth].forward {
                    depth += 1
                }
                var length = 0.0
                for index in (j - depth)..<j { length += 2 * graph.edgeLength(at: edges[index].edgeID) }
                spurs.append(SpurRun(tipNodeIndex: j, depth: depth, lengthMeters: length))
                j += depth
            } else {
                j += 1
            }
        }
        return spurs
    }

    /// Positions in the concatenated route's node list where it passes an
    /// intended turn-round waypoint (empty for drawings).
    static func turnaroundNodeIndices(legs: [RoutedLeg], waypoints: [ShapeWaypoint]) -> Set<Int> {
        let samples = Set(waypoints.filter(\.isTurnaround).map(\.sample))
        guard !samples.isEmpty else { return [] }
        var result: Set<Int> = []
        var nodeIndex = 0
        for leg in legs {
            nodeIndex += leg.route.edges.count
            if samples.contains(leg.toSample) { result.insert(nodeIndex) }
        }
        return result
    }

    /// Joints whose turn is a reversal: the same edge back, or a turn at least
    /// the profile's U-turn angle. Joints in `excluding` (node positions) do not count.
    static func countUTurns(edges: [RouteEdge], graph: RoutingGraph, profile: RoutingProfile,
                            excluding: Set<Int> = []) -> Int {
        var count = 0
        for index in 1..<max(edges.count, 1) where !excluding.contains(index) {
            let a = edges[index - 1], b = edges[index]
            if a.edgeID == b.edgeID && a.forward != b.forward { count += 1; continue }
            let angle = RoutingProfile.turnAngle(
                arrivalBearing: graph.arrivalBearing(edge: a.edgeID, forward: a.forward),
                departureBearing: graph.departureBearing(edge: b.edgeID, forward: b.forward))
            if angle.isFinite, angle >= profile.uTurnAngleDegrees { count += 1 }
        }
        return count
    }

    /// Routes one placed shape through its waypoints (strong component
    /// `componentID`), removing spurs by moving or skipping the waypoints that
    /// cause them. Returns `nil` if a mandatory waypoint cannot be snapped, a
    /// leg between mandatory waypoints cannot be routed, or (text, when
    /// `config.connectorDetourCap` is set) a connector leg is routed too far round.
    static func route(
        shape: NormalizedShape,
        placed: [GeoPoint],
        totalLengthMeters: Double,
        componentID: Int32,
        strong: StrongComponents,
        router: Router,
        profile: RoutingProfile,
        workspace: RoutingWorkspace,
        snapRadius: Double,
        tangents: [ShapePoint?],
        config: ShapeRoutingConfig
    ) -> RoutedShape? {
        guard let routed = routeThroughWaypoints(
            shape: shape, placed: placed, totalLengthMeters: totalLengthMeters, componentID: componentID, strong: strong,
            router: router, profile: profile, workspace: workspace, snapRadius: snapRadius, tangents: tangents,
            config: config) else { return nil }
        if let cap = config.connectorDetourCap,
           routed.legs.contains(where: { $0.isConnector && cap.exceeds(routedMeters: $0.route.lengthMeters,
                                                                          straightMeters: $0.straightMeters) }) {
            return nil
        }
        return routed
    }

    private static func routeThroughWaypoints(
        shape: NormalizedShape,
        placed: [GeoPoint],
        totalLengthMeters: Double,
        componentID: Int32,
        strong: StrongComponents,
        router: Router,
        profile: RoutingProfile,
        workspace: RoutingWorkspace,
        snapRadius: Double,
        tangents: [ShapePoint?],
        config: ShapeRoutingConfig
    ) -> RoutedShape? {
        let graph = router.graph
        let (indices, mandatory) = waypointIndices(shape: shape, totalLengthMeters: totalLengthMeters, config: config)
        var waypoints: [ShapeWaypoint] = []
        // Spacing of consecutive waypoints along the path, in metres.
        let spacing = totalLengthMeters / Double(shape.points.count - 1) * Double(max(1, indices.count > 1 ? (indices[1] - indices[0]) : 1))
        let maxAhead = max(config.minimumAheadMeters, config.maxAheadSpacingFactor * spacing)
        var strokeStarts: Set<Int> = [0]
        for jump in shape.jumpSegments { strokeStarts.insert(jump + 1) }
        let turnarounds = Set(shape.turnaroundSamples)
        for (position, sample) in indices.enumerated() {
            guard let node = snapWaypoint(placed[sample], tangent: tangents[sample], behind: strokeStarts.contains(sample),
                                          graph: graph, strong: strong, componentID: componentID,
                                          radius: snapRadius * config.snapRadiusFactor,
                                          orientationMeters: config.orientationWeight * snapRadius,
                                          maxAheadMeters: maxAhead) else {
                if mandatory[position] { return nil }
                continue
            }
            waypoints.append(ShapeWaypoint(sample: sample, node: node, mandatory: mandatory[position], ideal: placed[sample],
                                           isTurnaround: turnarounds.contains(sample)))
        }
        guard waypoints.count >= 2 else { return nil }
        // A closed shape ends where it starts: the last waypoint is the first one's node.
        if shape.isClosed, waypoints[0].sample == 0, waypoints[waypoints.count - 1].sample == shape.points.count - 1 {
            waypoints[waypoints.count - 1].node = waypoints[0].node
        }

        var dropped = 0
        var fixes = 0
        for round in 0...config.maximumSpurRounds {
            // Route every leg; a failing leg drops one of its (optional) waypoints.
            var legs: [RoutedLeg] = []
            routing: while true {
                legs.removeAll(keepingCapacity: true)
                for index in 0..<(waypoints.count - 1) {
                    let from = waypoints[index], to = waypoints[index + 1]
                    let straight = GeoMath.haversineMeters(graph.coordinate(at: from.node), graph.coordinate(at: to.node))
                    let limits = RoutingLimits(maxExpandedNodes: nil,
                                               maxCost: config.legCostFactor * straight + config.legCostSlackMeters)
                    var attempt = router.findRoute(from: from.node, to: to.node, profile: profile,
                                                   limits: limits, workspace: workspace)
                    // Both ends are mandatory (stroke ends, connectors): they lie in one strong
                    // component, so a route exists; retry once without the cost cap.
                    if case .failure = attempt, from.mandatory, to.mandatory {
                        attempt = router.findRoute(from: from.node, to: to.node, profile: profile,
                                                   limits: RoutingLimits(maxExpandedNodes: config.fallbackExpandedStates, maxCost: nil),
                                                   workspace: workspace)
                    }
                    if case let .success(leg) = attempt {
                        let isConnector = to.sample == from.sample + 1 && shape.jumpSegments.contains(from.sample)
                        legs.append(RoutedLeg(fromSample: from.sample, toSample: to.sample, isConnector: isConnector,
                                              route: leg, straightMeters: straight))
                        continue
                    }
                    // First try the plain nearest node for either end (the "road ahead" node can be
                    // a node that is only reachable around a long oneway loop), then skip a waypoint.
                    if useNearestNode(&waypoints[index], graph: graph, strong: strong, componentID: componentID,
                                      radius: snapRadius * config.snapRadiusFactor)
                        || useNearestNode(&waypoints[index + 1], graph: graph, strong: strong, componentID: componentID,
                                          radius: snapRadius * config.snapRadiusFactor) {
                        continue routing
                    }
                    guard dropped < config.maximumDroppedWaypoints else { return nil }
                    if !to.mandatory { waypoints.remove(at: index + 1) }
                    else if !from.mandatory { waypoints.remove(at: index) }
                    else { return nil }
                    dropped += 1
                    continue routing
                }
                break
            }

            let combined = concatenate(legs, profile: profile)
            let intended = turnaroundNodeIndices(legs: legs, waypoints: waypoints)
            let spurs = detectSpurs(edges: combined.edges, graph: graph).filter { !intended.contains($0.tipNodeIndex) }
            let uTurns = countUTurns(edges: combined.edges, graph: graph, profile: profile, excluding: intended)
            if round == config.maximumSpurRounds || spurs.isEmpty {
                return RoutedShape(route: combined, legs: legs, waypoints: waypoints, spurs: spurs,
                                   uTurnCount: uTurns, spurFixes: fixes, droppedWaypoints: dropped)
            }

            // Move or skip the optional waypoints sitting at spur tips.
            var removals: Set<Int> = []
            var moves: [Int: Int] = [:]
            for spur in spurs {
                let tip = combined.nodes[spur.tipNodeIndex]
                guard let index = waypoints.firstIndex(where: { $0.node == tip && !$0.mandatory && !$0.isTurnaround })
                else { continue }
                let base = combined.nodes[spur.tipNodeIndex - spur.depth]
                let distance = GeoMath.haversineMeters(graph.coordinate(at: base), waypoints[index].ideal)
                if distance <= config.spurMoveFactor * snapRadius * config.snapRadiusFactor { moves[index] = base }
                else { removals.insert(index) }
            }
            if moves.isEmpty && removals.isEmpty {
                return RoutedShape(route: combined, legs: legs, waypoints: waypoints, spurs: spurs,
                                   uTurnCount: uTurns, spurFixes: fixes, droppedWaypoints: dropped)
            }
            for (index, node) in moves { waypoints[index].node = node }
            for index in removals.sorted(by: >) { waypoints.remove(at: index) }
            fixes += moves.count + removals.count
        }
        return nil   // unreachable: the last round always returns
    }

    /// Concatenates leg routes (no turn penalty at joints), like `Router.findRoute(through:)`.
    static func concatenate(_ legs: [RoutedLeg], profile: RoutingProfile) -> Route {
        var edges: [RouteEdge] = []
        var nodes: [Int] = [legs[0].route.nodes[0]]
        var points: [GeoPoint] = []
        var length = 0.0, cost = 0.0, expanded = 0
        for leg in legs {
            edges += leg.route.edges
            nodes += leg.route.nodes.dropFirst()
            points += points.isEmpty ? leg.route.points[...] : leg.route.points.dropFirst()
            length += leg.route.lengthMeters
            cost += leg.route.cost
            expanded += leg.route.expandedStates
        }
        return Route(profile: profile.kind, edges: edges, nodes: nodes, lengthMeters: length, cost: cost,
                     points: points, expandedStates: expanded)
    }
}
