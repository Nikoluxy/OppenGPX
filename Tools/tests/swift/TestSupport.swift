import Foundation

// Reference helpers used only by the tests and the benchmarks. They are compiled together with the app's core sources
// (one module), so they can use its internal accessors, but they are not part of the app.

extension RoutingGraph {
    /// Brute-force nearest node: the reference the grid-based `nearestNode` is checked against.
    func bruteForceNearestNode(
        to point: GeoPoint,
        componentID: UInt16? = nil
    ) -> NearestNodeResult? {
        var best: NearestNodeResult?
        for id in 0..<nodeCount {
            if let componentID, nodeComponent(id) != componentID { continue }
            let distance = GeoMath.haversineMeters(point, coordinate(at: id))
            if best == nil || distance < best!.distanceMeters {
                best = NearestNodeResult(nodeID: id, distanceMeters: distance)
            }
        }
        return best
    }
}

extension Router {
    /// Concatenates consecutive legs `w0 -> w1 -> ... -> wn`. Each leg is an
    /// independent search; no turn penalty is charged at intermediate waypoints.
    func routeThrough(
        waypoints: [Int],
        profile: RoutingProfile,
        limits: RoutingLimits = .unlimited,
        workspace: RoutingWorkspace? = nil
    ) -> Route? {
        try? findRoute(through: waypoints, profile: profile, limits: limits, workspace: workspace).get()
    }

    /// Cost of an explicit edge sequence under `profile` (same model as the
    /// search). Returns `nil` if an edge is not traversable or the sequence is
    /// not connected.
    func pathCost(_ edges: [RouteEdge], profile: RoutingProfile) -> Double? {
        var total = 0.0
        var previous: RouteEdge?
        for step in edges {
            guard step.edgeID >= 0, step.edgeID < graph.edgeCount else { return nil }
            guard let edgeCost = self.edgeCost(step.edgeID, forward: step.forward, profile: profile) else { return nil }
            if let previous {
                let joint = previous.forward ? graph.edgeNodeB(previous.edgeID) : graph.edgeNodeA(previous.edgeID)
                let departure = step.forward ? graph.edgeNodeA(step.edgeID) : graph.edgeNodeB(step.edgeID)
                guard joint == departure else { return nil }
                total += profile.turnPenalty(
                    arrivalBearing: graph.arrivalBearing(edge: previous.edgeID, forward: previous.forward),
                    departureBearing: graph.departureBearing(edge: step.edgeID, forward: step.forward))
            }
            total += edgeCost
            previous = step
        }
        return total
    }
}
