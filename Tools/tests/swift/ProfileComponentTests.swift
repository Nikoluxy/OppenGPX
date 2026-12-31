import Foundation

// Tests: profile-aware components, snapping and router
// short-circuit. Compiled together with main.swift, RoutingTests.swift and
// OppenGPX/Core. Uses `expect` / `fail` from main.swift.

/// Independent reference: weak components by BFS over the public API only
/// (`node(at:)`, `adjacency(at:)`, `edge(at:)`, `RoutingProfile`). Returns the
/// label per node (-1 = no usable incident edge).
func referenceProfileComponents(graph: RoutingGraph, profile: RoutingProfile) -> [Int] {
    func usable(_ edge: RoutingEdge) -> Bool {
        guard profile.canTraverse(flags: edge.flags, forward: true)
                || profile.canTraverse(flags: edge.flags, forward: false) else { return false }
        return profile.costMultiplier(highway: edge.highwayClass, surface: edge.surfaceClass).isFinite
    }
    var label = [Int](repeating: -1, count: graph.nodeCount)
    var hasEdge = [Bool](repeating: false, count: graph.nodeCount)
    for edgeID in 0..<graph.edgeCount {
        let edge = graph.edge(at: edgeID)
        if usable(edge) { hasEdge[edge.nodeA] = true; hasEdge[edge.nodeB] = true }
    }
    var next = 0
    var stack: [Int] = []
    for seed in 0..<graph.nodeCount where hasEdge[seed] && label[seed] < 0 {
        label[seed] = next
        stack.append(seed)
        while let node = stack.popLast() {
            let record = graph.node(at: node)
            for index in record.firstAdjacency..<(record.firstAdjacency + record.adjacencyCount) {
                let adjacency = graph.adjacency(at: index)
                guard usable(graph.edge(at: adjacency.edgeID)), label[adjacency.otherNode] < 0 else { continue }
                label[adjacency.otherNode] = next
                stack.append(adjacency.otherNode)
            }
        }
        next += 1
    }
    return label
}

func runProfileComponentTests(store: BundledProvincePackStore, quick: Bool = false) throws {
    print("--- Profile components ---")
    var phaseStart = Date()
    func lap(_ label: String) {
        print(String(format: "     (%@: %.1f s)", label, Date().timeIntervalSince(phaseStart)))
        phaseStart = Date()
    }

    for code in quick ? ["TR-39", "TR-12"] : ["TR-39", "TR-12", "TR-06", "TR-34"] {
        let graph = try store.loadGraph(for: code)
        let router = Router(graph: graph)
        let workspace = router.makeWorkspace()

        for profile in [RoutingProfile.foot, .bicycle] {
            let components = graph.profileComponents(for: profile)

            // 1. Same partition as the independent reference BFS.
            let reference = referenceProfileComponents(graph: graph, profile: profile)
            var referenceToActual: [Int: Int32] = [:]
            var actualToReference: [Int32: Int] = [:]
            var usable = 0
            for node in 0..<graph.nodeCount {
                let actual = components.componentID(ofNode: node)
                expect((reference[node] < 0) == (actual < 0), "\(code) \(profile.kind) node \(node) usable mismatch")
                if reference[node] < 0 { continue }
                usable += 1
                if let mapped = referenceToActual[reference[node]] {
                    expect(mapped == actual, "\(code) \(profile.kind) reference component split at node \(node)")
                } else {
                    referenceToActual[reference[node]] = actual
                }
                if let mapped = actualToReference[actual] {
                    expect(mapped == reference[node], "\(code) \(profile.kind) components merged at node \(node)")
                } else {
                    actualToReference[actual] = reference[node]
                }
            }
            expect(usable == components.usableNodeCount, "\(code) \(profile.kind) usableNodeCount")
            expect(referenceToActual.count == components.count, "\(code) \(profile.kind) component count")

            // 2. IDs: dense, sizes descending, sizes add up, refine stored components.
            expect(components.sizes.count == components.count, "\(code) \(profile.kind) sizes length")
            expect(components.sizes.reduce(0, +) == usable, "\(code) \(profile.kind) sizes sum")
            expect(zip(components.sizes, components.sizes.dropFirst()).allSatisfy { $0 >= $1 },
                   "\(code) \(profile.kind) sizes not descending")
            var counted = [Int](repeating: 0, count: components.count)
            var storedComponent = [Int32: UInt16]()
            for node in 0..<graph.nodeCount {
                let id = components.componentID(ofNode: node)
                if id < 0 { continue }
                counted[Int(id)] += 1
                let stored = graph.componentID(ofNode: node)
                if let previous = storedComponent[id] {
                    expect(previous == stored, "\(code) \(profile.kind) profile component spans stored components")
                } else {
                    storedComponent[id] = stored
                }
            }
            expect(counted == components.sizes, "\(code) \(profile.kind) sizes match node labels")
            expect(graph.profileComponents(for: profile) === components, "\(code) \(profile.kind) not cached")
        }
        lap("\(code) reference BFS + invariants")
        print("PASS \(code): foot/bicycle components match reference BFS (foot \(graph.profileComponents(for: .foot).count), bicycle \(graph.profileComponents(for: .bicycle).count))")

        // 3. Router: success implies same profile component; different
        //    components give .unreachable without searching; agrees with Dijkstra.
        var rng = SplitMix64(seed: 0xC0DE ^ UInt64(graph.nodeCount))
        for profile in [RoutingProfile.foot, .bicycle] {
            let components = graph.profileComponents(for: profile)
            var routed = 0, shortCircuited = 0
            for _ in 0..<300 {
                let start = randomNode(graph: graph, component: nil, rng: &rng)
                let target = randomNode(graph: graph, component: graph.componentID(ofNode: start), rng: &rng)
                let startID = components.componentID(ofNode: start), targetID = components.componentID(ofNode: target)
                // The expansion cap keeps far-apart random pairs cheap; it never
                // affects the property under test (cross-component => .unreachable first).
                let result = router.findRoute(from: start, to: target, profile: profile,
                                              limits: RoutingLimits(maxExpandedNodes: 4_000), workspace: workspace)
                if start != target && (startID < 0 || startID != targetID) {
                    expect(result == .failure(.unreachable), "\(code) \(profile.kind) \(start)->\(target) must be unreachable")
                    shortCircuited += 1
                } else if case .success = result {
                    routed += 1
                }
                switch result {
                case .success:
                    expect(startID == targetID && startID >= 0, "\(code) \(profile.kind) route across profile components")
                case .failure(.expansionLimitReached):
                    expect(startID == targetID && startID >= 0, "\(code) \(profile.kind) searched across profile components")
                case .failure(.unreachable), .failure(.invalidNode), .failure(.differentComponents):
                    break
                default:
                    fail("\(code) \(profile.kind) unexpected failure \(result)")
                }
            }
            if code == "TR-39" || code == "TR-12" {
                // Exhaustive agreement with the reference Dijkstra on a few pairs.
                var checked = 0
                for _ in 0..<12 {
                    let start = randomNode(graph: graph, component: 0, rng: &rng)
                    let target = randomNode(graph: graph, component: 0, rng: &rng)
                    let reference = referenceDijkstraCost(graph: graph, from: start, to: target, profile: profile)
                    let actual = router.route(from: start, to: target, profile: profile, workspace: workspace)?.cost
                    expect((reference == nil) == (actual == nil), "\(code) \(profile.kind) reachability differs from reference")
                    if let reference, let actual { expect(abs(reference - actual) <= 1e-6 * max(1, reference), "cost differs") }
                    checked += 1
                }
                expect(checked == 12, "reference checks ran")
            }
            print("PASS \(code) \(profile.kind): \(routed) routes ok, \(shortCircuited) cross-component pairs short-circuited")
        }

        lap("\(code) router checks")
        // 4. Snapping equals brute force over qualifying nodes, and never returns
        //    a node without a usable edge or outside the requested component.
        var differsFromPlainSnap = 0
        for profile in [RoutingProfile.foot, .bicycle] {
            let components = graph.profileComponents(for: profile)
            for query in 0..<120 {
                let anchor = graph.coordinate(at: randomNode(graph: graph, component: nil, rng: &rng))
                let point = GeoPoint(latitude: anchor.latitude + Double.random(in: -0.004...0.004, using: &rng),
                                     longitude: anchor.longitude + Double.random(in: -0.004...0.004, using: &rng))
                let requiredID: Int32? = query % 3 == 0 ? Int32(Int.random(in: 0..<min(3, components.count), using: &rng)) : nil
                let limit: Double = query % 4 == 0 ? 400 : .infinity
                var best: (Int, Double)?
                for node in 0..<graph.nodeCount {
                    let id = components.componentID(ofNode: node)
                    if id < 0 { continue }
                    if let requiredID, id != requiredID { continue }
                    let distance = GeoMath.haversineMeters(point, graph.coordinate(at: node))
                    if distance <= limit, best == nil || distance < best!.1 { best = (node, distance) }
                }
                let snapped = graph.nearestNode(to: point, profile: profile, profileComponentID: requiredID,
                                                maxDistanceMeters: limit)
                expect(snapped?.nodeID == best?.0, "\(code) \(profile.kind) profile snap differs from brute force at query \(query)")
                if let snapped {
                    expect(components.componentID(ofNode: snapped.nodeID) >= 0, "snapped node has no usable edge")
                    if let plain = graph.nearestNode(to: point, maxDistanceMeters: limit), plain.nodeID != snapped.nodeID {
                        differsFromPlainSnap += 1
                    }
                }
            }
        }
        lap("\(code) snapping")
        print("PASS \(code): profile snapping = brute force (480 queries; \(differsFromPlainSnap) differ from plain nearest node)")
    }

    // 5. Different profile configuration of the same kind gets its own entry.
    let kirklareli = try store.loadGraph(for: "TR-34")
    let base = RoutingProfile.bicycle
    var surfaces = base.surfaceMultipliers
    var highways = base.highwayMultipliers
    highways[Int(OGPXFormat.HighwayClass.steps.rawValue)] = 1.5
    surfaces = surfaces.map { $0 }
    let withSteps = RoutingProfile(kind: .bicycle, highwayMultipliers: highways, surfaceMultipliers: surfaces,
                                   respectsOneway: true, allowsSteps: true, straightAngleDegrees: 30,
                                   uTurnAngleDegrees: 165, maxTurnPenaltyMeters: 25, uTurnPenaltyMeters: 200)
    let standard = kirklareli.profileComponents(for: .bicycle)
    let stepped = kirklareli.profileComponents(for: withSteps)
    expect(stepped !== standard, "profiles of one kind must not share a cache entry")
    expect(stepped.usableNodeCount > standard.usableNodeCount, "allowing steps must add usable nodes in Istanbul")
    expect(kirklareli.profileComponents(for: withSteps) === stepped, "second profile cached")
    print("PASS profile configuration is part of the cache key (usable nodes \(standard.usableNodeCount) -> \(stepped.usableNodeCount) with steps)")

    // 6. Concurrent first access on a fresh graph computes once.
    let fresh = try store.loadGraph(for: "TR-34")
    let box = ComponentsBox(count: 16)
    DispatchQueue.concurrentPerform(iterations: 16) { index in
        box.set(index, fresh.profileComponents(for: index % 2 == 0 ? .foot : .bicycle))
    }
    let results = box.values
    for index in 0..<16 {
        expect(results[index] === results[index % 2], "concurrent first access returned different instances")
    }
    expect(results[0] !== results[1], "foot and bicycle components must be distinct")
    print("PASS concurrent lazy computation: one shared instance per profile")

    // 7. Istanbul: the two sides stay separate; point routing snaps inside one profile component.
    let istanbul = fresh
    let router = Router(graph: istanbul)
    let workspace = router.makeWorkspace()
    var rng = SplitMix64(seed: 77)
    for profile in [RoutingProfile.foot, .bicycle] {
        var done = 0
        while done < 20 {
            let a = istanbul.coordinate(at: randomNode(graph: istanbul, component: nil, rng: &rng))
            let b = GeoPoint(latitude: a.latitude + Double.random(in: -0.02...0.02, using: &rng),
                             longitude: a.longitude + Double.random(in: -0.02...0.02, using: &rng))
            switch router.findRoute(fromPoint: a, toPoint: b, profile: profile, workspace: workspace) {
            case let .success(route):
                let components = istanbul.profileComponents(for: profile)
                expect(components.componentID(ofNode: route.startNode) == components.componentID(ofNode: route.endNode),
                       "point route crosses profile components")
                expect(components.componentID(ofNode: route.startNode) >= 0, "point route starts on unusable node")
            case .failure(.unreachable): break      // oneway only; allowed
            case let .failure(reason): fail("point route failed: \(reason)")
            }
            done += 1
        }
    }
    print("PASS Istanbul point routing stays inside one profile component")
}

final class ComponentsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ProfileComponents?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: ProfileComponents) { lock.lock(); storage[index] = value; lock.unlock() }
    var values: [ProfileComponents] { lock.lock(); defer { lock.unlock() }; return storage.map { $0! } }
}
