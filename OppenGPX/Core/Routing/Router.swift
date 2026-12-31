import Foundation

/// One traversed edge of a route.
public struct RouteEdge: Equatable, Hashable, Sendable {
    public let edgeID: Int
    /// `true` when travelled `nodeA -> nodeB`.
    public let forward: Bool

    public init(edgeID: Int, forward: Bool) {
        self.edgeID = edgeID
        self.forward = forward
    }
}

/// Result of a successful search.
public struct Route: Equatable, Sendable {
    public let profile: RoutingProfile.Kind
    /// Traversed edges in order.
    public let edges: [RouteEdge]
    /// Visited nodes: `edges.count + 1` entries (one entry for an empty route).
    public let nodes: [Int]
    /// Sum of stored edge lengths.
    public let lengthMeters: Double
    /// Total cost under the profile (edge costs + turn penalties).
    public let cost: Double
    /// Full polyline in travel direction without duplicated joints.
    public let points: [GeoPoint]
    /// Number of search states (directed edges) expanded, summed over legs.
    public let expandedStates: Int

    public var startNode: Int { nodes.first ?? -1 }
    public var endNode: Int { nodes.last ?? -1 }
}

/// Why a search did not return a route.
public indirect enum RoutingFailure: Error, Equatable, Sendable {
    /// A node ID is outside the graph.
    case invalidNode(Int)
    /// Start and target lie in different connected components; no search ran.
    case differentComponents(from: UInt16, to: UInt16)
    /// Same component, but the profile's access/oneway rules leave no path.
    case unreachable
    /// `RoutingLimits.maxExpandedNodes` was reached before the target.
    case expansionLimitReached(expanded: Int)
    /// Every remaining candidate exceeds `RoutingLimits.maxCost`.
    case costLimitReached(maxCost: Double)
    /// `findRoute(through:)` needs at least two waypoints.
    case notEnoughWaypoints
    /// No node within `maxSnapDistanceMeters` of a point.
    case snapFailed(GeoPoint)
    /// Leg `index` (waypoint `index` -> `index + 1`) failed.
    case leg(index: Int, reason: RoutingFailure)
}

/// Optional guards against very long searches.
public struct RoutingLimits: Equatable, Sendable {
    /// Maximum number of expanded search states (directed edges).
    public var maxExpandedNodes: Int?
    /// Maximum route cost (metres-equivalent).
    public var maxCost: Double?

    public init(maxExpandedNodes: Int? = nil, maxCost: Double? = nil) {
        self.maxExpandedNodes = maxExpandedNodes
        self.maxCost = maxCost
    }

    public static let unlimited = RoutingLimits()
}

/// Reusable scratch memory for one search at a time.
///
/// Sized for one graph: `2 × edgeCount` directed-edge states and `nodeCount`
/// heuristic cache slots. Entries are invalidated with a generation counter,
/// so a new search does not clear or allocate the arrays. Not thread-safe:
/// give every concurrent task its own workspace.
public final class RoutingWorkspace {
    public let stateCount: Int
    public let nodeCount: Int

    let cost: UnsafeMutablePointer<Double>
    let parent: UnsafeMutablePointer<Int32>
    let stateStamp: UnsafeMutablePointer<UInt32>
    let heuristic: UnsafeMutablePointer<Double>
    let heuristicStamp: UnsafeMutablePointer<UInt32>
    var heap = BinaryHeap()
    private(set) var generation: UInt32 = 0

    public init(stateCount: Int, nodeCount: Int) {
        precondition(stateCount > 0 && nodeCount > 0)
        self.stateCount = stateCount
        self.nodeCount = nodeCount
        cost = .allocate(capacity: stateCount)
        parent = .allocate(capacity: stateCount)
        stateStamp = .allocate(capacity: stateCount)
        stateStamp.initialize(repeating: 0, count: stateCount)
        heuristic = .allocate(capacity: nodeCount)
        heuristicStamp = .allocate(capacity: nodeCount)
        heuristicStamp.initialize(repeating: 0, count: nodeCount)
        heap.reserveCapacity(4_096)
    }

    public convenience init(graph: RoutingGraph) {
        self.init(stateCount: 2 * graph.edgeCount, nodeCount: graph.nodeCount)
    }

    deinit {
        cost.deallocate()
        parent.deallocate()
        stateStamp.deallocate()
        heuristic.deallocate()
        heuristicStamp.deallocate()
    }

    /// Approximate resident size of the scratch arrays.
    public var allocatedBytes: Int {
        stateCount * (8 + 4 + 4) + nodeCount * (8 + 4) + heap.capacity * MemoryLayout<HeapEntry>.stride
    }

    func matches(_ graph: RoutingGraph) -> Bool {
        stateCount == 2 * graph.edgeCount && nodeCount == graph.nodeCount
    }

    /// Starts a new search: bumps the generation instead of clearing arrays.
    func beginSearch() {
        if generation == UInt32.max {
            stateStamp.update(repeating: 0, count: stateCount)
            heuristicStamp.update(repeating: 0, count: nodeCount)
            generation = 0
        }
        generation &+= 1
        heap.removeAll()
    }
}

struct HeapEntry {
    var key: Double      // f = g + h
    var cost: Double     // g at push time (stale check)
    var state: Int32
}

/// Min-heap on `key` with lazy deletion (stale entries are skipped on pop).
struct BinaryHeap {
    private var items: [HeapEntry] = []

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }
    var capacity: Int { items.capacity }

    mutating func reserveCapacity(_ n: Int) { items.reserveCapacity(n) }
    mutating func removeAll() { items.removeAll(keepingCapacity: true) }

    @inline(__always)
    mutating func push(_ entry: HeapEntry) {
        items.append(entry)
        var child = items.count - 1
        items.withUnsafeMutableBufferPointer { buffer in
            let moving = buffer[child]
            while child > 0 {
                let parent = (child - 1) >> 1
                if buffer[parent].key <= moving.key { break }
                buffer[child] = buffer[parent]
                child = parent
            }
            buffer[child] = moving
        }
    }

    @inline(__always)
    mutating func pop() -> HeapEntry? {
        guard let last = items.popLast() else { return nil }
        if items.isEmpty { return last }
        return items.withUnsafeMutableBufferPointer { buffer -> HeapEntry in
            let top = buffer[0]
            let count = buffer.count
            var index = 0
            while true {
                let left = 2 * index + 1
                if left >= count { break }
                let right = left + 1
                let smaller = (right < count && buffer[right].key < buffer[left].key) ? right : left
                if buffer[smaller].key >= last.key { break }
                buffer[index] = buffer[smaller]
                index = smaller
            }
            buffer[index] = last
            return top
        }
    }
}

/// Edge-based A* over a `RoutingGraph`.
///
/// Search states are directed edges (`state = 2 × edgeID + (forward ? 0 : 1)`),
/// so turn penalties can depend on the incoming and outgoing edge. The
/// heuristic is straight-line (haversine) distance to the target times the
/// profile's smallest cost multiplier, which is admissible and consistent
/// because every stored edge length is at least the great-circle distance
/// between its stored endpoints (a guarantee of the pack format).
///
/// `Router` is an immutable value and `Sendable`; run concurrent searches with
/// one `RoutingWorkspace` per task.
public struct Router: Sendable {
    public let graph: RoutingGraph

    public init(graph: RoutingGraph) {
        self.graph = graph
    }

    public func makeWorkspace() -> RoutingWorkspace {
        RoutingWorkspace(graph: graph)
    }

    // MARK: - Public API

    /// Best route between two nodes, or `nil` (see `findRoute` for the reason).
    public func route(
        from start: Int,
        to target: Int,
        profile: RoutingProfile,
        limits: RoutingLimits = .unlimited,
        workspace: RoutingWorkspace? = nil
    ) -> Route? {
        try? findRoute(from: start, to: target, profile: profile, limits: limits, workspace: workspace).get()
    }

    /// Best route between two nodes with the failure reason.
    public func findRoute(
        from start: Int,
        to target: Int,
        profile: RoutingProfile,
        limits: RoutingLimits = .unlimited,
        workspace: RoutingWorkspace? = nil
    ) -> Result<Route, RoutingFailure> {
        let workspace = workspace ?? makeWorkspace()
        precondition(workspace.matches(graph), "workspace was created for a different graph")
        return search(from: start, to: target, profile: profile, limits: limits, workspace: workspace)
    }

    public func findRoute(
        through waypoints: [Int],
        profile: RoutingProfile,
        limits: RoutingLimits = .unlimited,
        workspace: RoutingWorkspace? = nil
    ) -> Result<Route, RoutingFailure> {
        guard waypoints.count >= 2 else { return .failure(.notEnoughWaypoints) }
        let workspace = workspace ?? makeWorkspace()
        var edges: [RouteEdge] = []
        var nodes: [Int] = [waypoints[0]]
        var points: [GeoPoint] = []
        var length = 0.0
        var cost = 0.0
        var expanded = 0
        for index in 0..<(waypoints.count - 1) {
            switch findRoute(from: waypoints[index], to: waypoints[index + 1], profile: profile,
                             limits: limits, workspace: workspace) {
            case let .failure(reason):
                return .failure(.leg(index: index, reason: reason))
            case let .success(leg):
                edges += leg.edges
                nodes += leg.nodes.dropFirst()
                points += points.isEmpty ? leg.points[...] : leg.points.dropFirst()
                length += leg.lengthMeters
                cost += leg.cost
                expanded += leg.expandedStates
            }
        }
        return .success(Route(profile: profile.kind, edges: edges, nodes: nodes, lengthMeters: length,
                              cost: cost, points: points, expandedStates: expanded))
    }

    /// Snaps a map point to the nearest node `profile` can use (at least one
    /// usable incident edge), optionally restricted to one profile component.
    public func snap(
        _ point: GeoPoint,
        profile: RoutingProfile,
        profileComponentID: Int32? = nil,
        strongComponentID: Int32? = nil,
        maxDistanceMeters: Double = .infinity
    ) -> NearestNodeResult? {
        graph.nearestNode(to: point, profile: profile, profileComponentID: profileComponentID,
                          strongComponentID: strongComponentID, maxDistanceMeters: maxDistanceMeters)
    }

    /// Snaps a map point to a node, optionally restricted to a component.
    public func snap(
        _ point: GeoPoint,
        inComponent componentID: UInt16? = nil,
        maxDistanceMeters: Double = .infinity
    ) -> NearestNodeResult? {
        if let componentID {
            return graph.nearestNode(to: point, inComponent: componentID, maxDistanceMeters: maxDistanceMeters)
        }
        return graph.nearestNode(to: point, maxDistanceMeters: maxDistanceMeters)
    }

    /// Routes between two map points. Both ends snap to nodes the profile can
    /// use. The start snaps to its nearest usable node (inside the strong
    /// component `strongComponentID` if given); the end snaps to the nearest
    /// usable node in the start node's strong component, so the endpoints can
    /// always reach each other.
    public func findRoute(
        fromPoint start: GeoPoint,
        toPoint end: GeoPoint,
        profile: RoutingProfile,
        strongComponentID: Int32? = nil,
        maxSnapDistanceMeters: Double = .infinity,
        limits: RoutingLimits = .unlimited,
        workspace: RoutingWorkspace? = nil
    ) -> Result<Route, RoutingFailure> {
        guard let startNode = snap(start, profile: profile, strongComponentID: strongComponentID,
                                   maxDistanceMeters: maxSnapDistanceMeters) else {
            return .failure(.snapFailed(start))
        }
        let component = graph.strongComponents(for: profile).id(startNode.nodeID)
        guard let endNode = snap(end, profile: profile, strongComponentID: component,
                                 maxDistanceMeters: maxSnapDistanceMeters) else {
            return .failure(.snapFailed(end))
        }
        return findRoute(from: startNode.nodeID, to: endNode.nodeID, profile: profile,
                         limits: limits, workspace: workspace)
    }

    /// `length × multipliers` for one directed edge, or `nil` if forbidden.
    public func edgeCost(_ edgeID: Int, forward: Bool, profile: RoutingProfile) -> Double? {
        let record = graph.edgeRecordOffset(edgeID)
        let flags = graph.u8(record + OGPXFormat.EdgeOffset.flags)
        guard profile.canTraverse(flags: flags, forward: forward) else { return nil }
        let multiplier = profile.costMultiplier(
            highwayRaw: graph.u8(record + OGPXFormat.EdgeOffset.highwayClass),
            surfaceRaw: graph.u8(record + OGPXFormat.EdgeOffset.surfaceClass))
        guard multiplier.isFinite else { return nil }
        return Double(graph.f32(record + OGPXFormat.EdgeOffset.lengthMeters)) * multiplier
    }

    // MARK: - Search

    private func search(
        from start: Int,
        to target: Int,
        profile: RoutingProfile,
        limits: RoutingLimits,
        workspace ws: RoutingWorkspace
    ) -> Result<Route, RoutingFailure> {
        guard start >= 0, start < graph.nodeCount else { return .failure(.invalidNode(start)) }
        guard target >= 0, target < graph.nodeCount else { return .failure(.invalidNode(target)) }
        let startComponent = graph.nodeComponent(start)
        let targetComponent = graph.nodeComponent(target)
        guard startComponent == targetComponent else {
            return .failure(.differentComponents(from: startComponent, to: targetComponent))
        }
        if start == target {
            return .success(Route(profile: profile.kind, edges: [], nodes: [start], lengthMeters: 0, cost: 0,
                                  points: [graph.coordinate(at: start)], expandedStates: 0))
        }

        // Profile components (weak connectivity over edges this profile can
        // use): different components, or a node with no usable edge, can never
        // be connected, so no search is needed.
        let profileComponents = graph.profileComponents(for: profile)
        let startProfileComponent = profileComponents.id(start)
        guard startProfileComponent >= 0, startProfileComponent == profileComponents.id(target) else {
            return .failure(.unreachable)
        }
        // Directed profiles (bicycle): strong components + reach classes rule out
        // pairs that only oneway restrictions separate.
        if profile.respectsOneway,
           graph.strongComponents(for: profile).reachability(from: start, to: target) == .impossible {
            return .failure(.unreachable)
        }

        // Cheap exits: no usable edge leaves the start or enters the target
        // (e.g. a node only on foot-only ways for the bicycle profile). Without
        // this, the search would exhaust everything reachable from the start.
        guard hasUsableEdge(at: start, leaving: true, profile: profile),
              hasUsableEdge(at: target, leaving: false, profile: profile) else {
            return .failure(.unreachable)
        }

        ws.beginSearch()
        let generation = ws.generation
        let maxExpanded = limits.maxExpandedNodes ?? Int.max
        let maxCost = limits.maxCost ?? .infinity

        // Heuristic: haversine(node, target) × minimum multiplier. The tiny
        // scale-down absorbs last-ulp differences between the builder's and
        // this haversine; it keeps h a strict lower bound.
        let targetLatitude = Double(graph.nodeLatitudeRaw(target)) / OGPXFormat.coordinateScale * .pi / 180.0
        let targetLongitude = Double(graph.nodeLongitudeRaw(target)) / OGPXFormat.coordinateScale * .pi / 180.0
        let cosTarget = cos(targetLatitude)
        let heuristicScale = profile.minimumCostMultiplier * (1.0 - 1e-9) * 2.0 * GeoMath.earthRadiusMeters

        @inline(__always)
        func heuristic(_ node: Int) -> Double {
            if ws.heuristicStamp[node] == generation { return ws.heuristic[node] }
            let latitude = Double(graph.nodeLatitudeRaw(node)) / OGPXFormat.coordinateScale * .pi / 180.0
            let longitude = Double(graph.nodeLongitudeRaw(node)) / OGPXFormat.coordinateScale * .pi / 180.0
            let sinLat = sin((targetLatitude - latitude) * 0.5)
            let sinLon = sin((targetLongitude - longitude) * 0.5)
            let h = sinLat * sinLat + cos(latitude) * cosTarget * sinLon * sinLon
            let value = heuristicScale * asin(min(1.0, h.squareRoot()))
            ws.heuristic[node] = value
            ws.heuristicStamp[node] = generation
            return value
        }

        @inline(__always)
        func relax(state: Int, cost newCost: Double, parent: Int32, head: Int) {
            if ws.stateStamp[state] == generation && ws.cost[state] <= newCost { return }
            ws.stateStamp[state] = generation
            ws.cost[state] = newCost
            ws.parent[state] = parent
            ws.heap.push(HeapEntry(key: newCost + heuristic(head), cost: newCost, state: Int32(state)))
        }

        // Seed: every traversable edge leaving `start`, no turn penalty.
        let (startFirst, startCount) = graph.nodeAdjacency(start)
        for index in startFirst..<(startFirst + startCount) {
            let edgeID = graph.adjacencyEdge(index)
            let other = graph.adjacencyOther(index)
            let nodeA = graph.edgeNodeA(edgeID)
            let isLoop = nodeA == graph.edgeNodeB(edgeID)
            for forward in isLoop ? [true, false] : [nodeA == start] {
                guard let edgeCost = self.edgeCost(edgeID, forward: forward, profile: profile) else { continue }
                relax(state: 2 * edgeID + (forward ? 0 : 1), cost: edgeCost, parent: -1, head: other)
            }
        }

        var expanded = 0
        while let entry = ws.heap.pop() {
            let state = Int(entry.state)
            if entry.cost != ws.cost[state] { continue }        // stale entry
            if entry.key > maxCost { return .failure(.costLimitReached(maxCost: maxCost)) }

            let edgeID = state >> 1
            let forward = state & 1 == 0
            let head = forward ? graph.edgeNodeB(edgeID) : graph.edgeNodeA(edgeID)
            if head == target {
                return .success(buildRoute(endState: state, start: start, profile: profile,
                                           cost: entry.cost, expanded: expanded, workspace: ws))
            }
            if expanded >= maxExpanded { return .failure(.expansionLimitReached(expanded: expanded)) }
            expanded += 1

            let arrival = graph.arrivalBearing(edge: edgeID, forward: forward)
            let (first, count) = graph.nodeAdjacency(head)
            for index in first..<(first + count) {
                let nextEdge = graph.adjacencyEdge(index)
                let other = graph.adjacencyOther(index)
                let record = graph.edgeRecordOffset(nextEdge)
                let flags = graph.u8(record + OGPXFormat.EdgeOffset.flags)
                let nodeA = Int(graph.u32(record + OGPXFormat.EdgeOffset.nodeA))
                let nodeB = Int(graph.u32(record + OGPXFormat.EdgeOffset.nodeB))
                let multiplier = profile.costMultiplier(
                    highwayRaw: graph.u8(record + OGPXFormat.EdgeOffset.highwayClass),
                    surfaceRaw: graph.u8(record + OGPXFormat.EdgeOffset.surfaceClass))
                guard multiplier.isFinite else { continue }
                let base = Double(graph.f32(record + OGPXFormat.EdgeOffset.lengthMeters)) * multiplier

                // A loop edge (nodeA == nodeB) can be taken in both directions.
                var direction = nodeA == head ? 0 : 1
                let lastDirection = nodeA == nodeB ? 1 : direction
                while direction <= lastDirection {
                    let nextForward = direction == 0
                    direction += 1
                    guard profile.canTraverse(flags: flags, forward: nextForward) else { continue }
                    let departure = graph.departureBearing(edge: nextEdge, forward: nextForward)
                    let newCost = entry.cost + base
                        + profile.turnPenalty(arrivalBearing: arrival, departureBearing: departure)
                    relax(state: 2 * nextEdge + (nextForward ? 0 : 1), cost: newCost,
                          parent: Int32(state), head: other)
                }
            }
        }
        return .failure(.unreachable)
    }

    /// Whether `node` has at least one edge the profile may use to leave
    /// (`leaving == true`) or to arrive at (`leaving == false`) the node.
    func hasUsableEdge(at node: Int, leaving: Bool, profile: RoutingProfile) -> Bool {
        let (first, count) = graph.nodeAdjacency(node)
        for index in first..<(first + count) {
            let edgeID = graph.adjacencyEdge(index)
            let nodeA = graph.edgeNodeA(edgeID)
            let isLoop = nodeA == graph.edgeNodeB(edgeID)
            // Leaving node A (or arriving at B) is the forward direction.
            let forwardDirection = leaving ? nodeA == node : nodeA != node
            for forward in isLoop ? [true, false] : [forwardDirection] where edgeCost(edgeID, forward: forward, profile: profile) != nil {
                return true
            }
        }
        return false
    }

    private func buildRoute(
        endState: Int,
        start: Int,
        profile: RoutingProfile,
        cost: Double,
        expanded: Int,
        workspace ws: RoutingWorkspace
    ) -> Route {
        var states: [Int] = []
        var state = endState
        while state >= 0 {
            states.append(state)
            state = Int(ws.parent[state])
        }
        states.reverse()

        var edges: [RouteEdge] = []
        edges.reserveCapacity(states.count)
        var nodes: [Int] = [start]
        nodes.reserveCapacity(states.count + 1)
        var points: [GeoPoint] = []
        var length = 0.0
        for (index, state) in states.enumerated() {
            let edgeID = state >> 1
            let forward = state & 1 == 0
            edges.append(RouteEdge(edgeID: edgeID, forward: forward))
            nodes.append(forward ? graph.edgeNodeB(edgeID) : graph.edgeNodeA(edgeID))
            length += graph.edgeLength(at: edgeID)
            graph.appendGeometry(ofEdge: edgeID, forward: forward, skipFirst: index > 0, to: &points)
        }
        return Route(profile: profile.kind, edges: edges, nodes: nodes, lengthMeters: length,
                     cost: cost, points: points, expandedStates: expanded)
    }
}
