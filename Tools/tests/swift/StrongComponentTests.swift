import Foundation

// Tests: strongly connected components, reach classes,
// strong-component snapping. Uses `expect` / `fail` from main.swift.

/// Directed successor / predecessor lists built from the public API only.
func referenceDirectedLists(graph: RoutingGraph, profile: RoutingProfile) -> (succ: [[Int32]], pred: [[Int32]], hasEdge: [Bool]) {
    var succ = [[Int32]](repeating: [], count: graph.nodeCount)
    var pred = [[Int32]](repeating: [], count: graph.nodeCount)
    var hasEdge = [Bool](repeating: false, count: graph.nodeCount)
    for edgeID in 0..<graph.edgeCount {
        let edge = graph.edge(at: edgeID)
        guard profile.costMultiplier(highway: edge.highwayClass, surface: edge.surfaceClass).isFinite else { continue }
        let forward = profile.canTraverse(flags: edge.flags, forward: true)
        let backward = profile.canTraverse(flags: edge.flags, forward: false)
        if forward || backward { hasEdge[edge.nodeA] = true; hasEdge[edge.nodeB] = true }
        if forward { succ[edge.nodeA].append(Int32(edge.nodeB)); pred[edge.nodeB].append(Int32(edge.nodeA)) }
        if backward { succ[edge.nodeB].append(Int32(edge.nodeA)); pred[edge.nodeA].append(Int32(edge.nodeB)) }
    }
    return (succ, pred, hasEdge)
}

/// Independent Kosaraju (iterative). Label per node, -1 = no usable incident edge.
func referenceStrongComponents(succ: [[Int32]], pred: [[Int32]], hasEdge: [Bool]) -> [Int] {
    let n = succ.count
    var visited = [Bool](repeating: false, count: n)
    var order: [Int] = []
    for root in 0..<n where hasEdge[root] && !visited[root] {
        var stack: [(Int, Int)] = [(root, 0)]
        visited[root] = true
        while let (v, i) = stack.last {
            if i < succ[v].count {
                stack[stack.count - 1].1 += 1
                let w = Int(succ[v][i])
                if !visited[w] { visited[w] = true; stack.append((w, 0)) }
            } else {
                order.append(v)
                stack.removeLast()
            }
        }
    }
    var label = [Int](repeating: -1, count: n)
    var next = 0
    for root in order.reversed() where label[root] < 0 {
        var stack = [root]
        label[root] = next
        while let v = stack.popLast() {
            for w in pred[v] where label[Int(w)] < 0 { label[Int(w)] = next; stack.append(Int(w)) }
        }
        next += 1
    }
    return label
}

func directedReachable(from source: Int, succ: [[Int32]]) -> [Bool] {
    var seen = [Bool](repeating: false, count: succ.count)
    seen[source] = true
    var stack = [source]
    while let v = stack.popLast() {
        for w in succ[v] where !seen[Int(w)] { seen[Int(w)] = true; stack.append(Int(w)) }
    }
    return seen
}

func runStrongComponentTests(store: BundledProvincePackStore, quick: Bool = false) throws {
    print("--- Strong components ---")
    for code in quick ? ["TR-39", "TR-12"] : ["TR-39", "TR-12", "TR-06", "TR-34"] {
        let graph = try store.loadGraph(for: code)
        let router = Router(graph: graph)
        let workspace = router.makeWorkspace()
        let profile = RoutingProfile.bicycle
        let weak = graph.profileComponents(for: profile)
        let strong = graph.strongComponents(for: profile)
        expect(graph.strongComponents(for: profile) === strong, "\(code) strong components cached")
        expect(!strong.isSymmetric, "\(code) bicycle is directed")

        // Foot: symmetric, strong == weak.
        let footStrong = graph.strongComponents(for: .foot)
        expect(footStrong.isSymmetric && footStrong.count == graph.profileComponents(for: .foot).count, "\(code) foot strong == weak")
        for node in stride(from: 0, to: graph.nodeCount, by: 7) {
            expect(footStrong.componentID(ofNode: node) == graph.profileComponents(for: .foot).componentID(ofNode: node),
                   "\(code) foot strong id")
        }

        // Partition equals the independent Kosaraju.
        let (succ, pred, hasEdge) = referenceDirectedLists(graph: graph, profile: profile)
        let reference = referenceStrongComponents(succ: succ, pred: pred, hasEdge: hasEdge)
        var forward: [Int: Int32] = [:], backward: [Int32: Int] = [:]
        for node in 0..<graph.nodeCount {
            let id = strong.componentID(ofNode: node)
            expect((reference[node] < 0) == (id < 0), "\(code) strong usable flag at \(node)")
            if id < 0 { continue }
            if let mapped = forward[reference[node]] { expect(mapped == id, "\(code) SCC split at \(node)") } else { forward[reference[node]] = id }
            if let mapped = backward[id] { expect(mapped == reference[node], "\(code) SCC merged at \(node)") } else { backward[id] = reference[node] }
        }
        expect(forward.count == strong.count, "\(code) SCC count \(forward.count) vs \(strong.count)")
        expect(zip(strong.sizes, strong.sizes.dropFirst()).allSatisfy { $0 >= $1 }, "\(code) SCC sizes descending")
        expect(strong.sizes.reduce(0, +) == weak.usableNodeCount, "\(code) SCC sizes sum")
        // Strong refines weak.
        var weakOf: [Int32: Int32] = [:]
        for node in 0..<graph.nodeCount where strong.componentID(ofNode: node) >= 0 {
            let id = strong.componentID(ofNode: node)
            if let known = weakOf[id] { expect(known == weak.componentID(ofNode: node), "\(code) SCC spans weak components") }
            else { weakOf[id] = weak.componentID(ofNode: node) }
        }
        print("PASS \(code) bicycle: \(strong.count) strong components (weak \(weak.count)) match reference Kosaraju; largest \(strong.sizes[0]) of \(weak.usableNodeCount) usable nodes")

        // Reachability verdicts are sound against exhaustive directed BFS.
        var rng = SplitMix64(seed: 0x5CC ^ UInt64(graph.nodeCount))
        var guaranteed = 0, impossible = 0, unknown = 0
        let sources = code == "TR-34" ? 12 : (code == "TR-06" ? 25 : 60)
        for _ in 0..<sources {
            let source = randomNode(graph: graph, component: nil, rng: &rng)
            let reachable = directedReachable(from: source, succ: succ)
            for _ in 0..<(code == "TR-34" ? 400 : 1_500) {
                let target = Int.random(in: 0..<graph.nodeCount, using: &rng)
                if target == source { continue }
                switch strong.reachability(from: source, to: target) {
                case .guaranteed: expect(reachable[target], "\(code) \(source)->\(target) guaranteed but unreachable"); guaranteed += 1
                case .impossible: expect(!reachable[target], "\(code) \(source)->\(target) impossible but reachable"); impossible += 1
                case .unknown: unknown += 1
                }
            }
        }
        print("PASS \(code) reachability verdicts sound: \(guaranteed) guaranteed, \(impossible) impossible, \(unknown) unknown")

        // Router agrees: guaranteed pairs are routed, impossible pairs fail fast.
        var routed = 0, skipped = 0
        for _ in 0..<150 {
            let source = randomNode(graph: graph, component: nil, rng: &rng)
            let target = randomNode(graph: graph, component: graph.componentID(ofNode: source), rng: &rng)
            if source == target { continue }
            let verdict = strong.reachability(from: source, to: target)
            let weakSame = weak.componentID(ofNode: source) >= 0 && weak.componentID(ofNode: source) == weak.componentID(ofNode: target)
            if verdict == .guaranteed {
                expect(weakSame, "guaranteed implies same weak component")
                let result = router.findRoute(from: source, to: target, profile: profile,
                                              limits: RoutingLimits(maxExpandedNodes: 300_000), workspace: workspace)
                if case .success = result { routed += 1 }
                else if case .failure(.expansionLimitReached) = result {}
                else { fail("\(code) guaranteed pair \(source)->\(target) failed: \(result)") }
            } else if verdict == .impossible {
                expect(router.findRoute(from: source, to: target, profile: profile, workspace: workspace) == .failure(.unreachable),
                       "\(code) impossible pair must be .unreachable")
                skipped += 1
            }
        }
        print("PASS \(code) router: \(routed) guaranteed pairs routed, \(skipped) impossible pairs rejected immediately")

        // Strong-component snapping equals brute force and yields mutually reachable nodes.
        var snapped: [Int] = []
        for query in 0..<80 {
            let anchor = graph.coordinate(at: randomNode(graph: graph, component: nil, rng: &rng))
            let point = GeoPoint(latitude: anchor.latitude + Double.random(in: -0.003...0.003, using: &rng),
                                 longitude: anchor.longitude + Double.random(in: -0.003...0.003, using: &rng))
            let required = Int32(query % 3)
            if Int(required) >= strong.count { continue }
            var best: (Int, Double)?
            for node in 0..<graph.nodeCount where strong.componentID(ofNode: node) == required {
                let d = GeoMath.haversineMeters(point, graph.coordinate(at: node))
                if best == nil || d < best!.1 { best = (node, d) }
            }
            let result = graph.nearestNode(to: point, profile: profile, strongComponentID: required)
            expect(result?.nodeID == best?.0, "\(code) strong snap differs from brute force")
            if required == 0, let result { snapped.append(result.nodeID) }
        }
        for pair in zip(snapped, snapped.dropFirst()).prefix(12) where pair.0 != pair.1 {
            for (a, b) in [(pair.0, pair.1), (pair.1, pair.0)] {
                let result = router.findRoute(from: a, to: b, profile: profile,
                                              limits: RoutingLimits(maxExpandedNodes: 400_000), workspace: workspace)
                if case .failure(.expansionLimitReached) = result { continue }
                if case .success = result { continue }
                fail("\(code) nodes snapped into one strong component must reach each other: \(result)")
            }
        }
        print("PASS \(code) strong snapping = brute force; snapped nodes reach each other both ways")
    }

    // Concurrent first access: one instance.
    let fresh = try store.loadGraph(for: "TR-06")
    let box = StrongBox(count: 12)
    DispatchQueue.concurrentPerform(iterations: 12) { box.set($0, fresh.strongComponents(for: .bicycle)) }
    let values = box.values
    expect(values.allSatisfy { $0 === values[0] }, "concurrent strong component computation shares one instance")
    print("PASS concurrent lazy strong computation")
}

final class StrongBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [StrongComponents?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ value: StrongComponents) { lock.lock(); storage[index] = value; lock.unlock() }
    var values: [StrongComponents] { lock.lock(); defer { lock.unlock() }; return storage.map { $0! } }
}
