import Foundation

/// Weakly connected components of a graph restricted to the edges one routing
/// profile can use.
///
/// An edge counts when the profile may traverse it in at least one direction
/// (oneway is treated as undirected) and its cost multiplier is finite. Two
/// nodes in different profile components can never be connected by a route for
/// that profile; two nodes in the same one usually can (only a oneway rule can
/// still make a pair unreachable).
///
/// Component IDs are `0 ..< count`, assigned by descending node count (ties:
/// lowest first node), so `0` is the largest. A node with no usable incident
/// edge has `noComponent` (-1). Because the edge set is a subset of the full
/// graph, every profile component lies inside one stored component.
///
/// Immutable after `init`; safe to share between tasks.
public final class ProfileComponents: @unchecked Sendable {
    /// ID of nodes that have no edge the profile can use.
    public static let noComponent: Int32 = -1

    public let profile: RoutingProfile
    public let nodeCount: Int
    /// Number of components (nodes without usable edges are not counted).
    public let count: Int
    /// Node count per component, indexed by component ID (descending).
    public let sizes: [Int]
    /// Nodes with at least one usable incident edge.
    public let usableNodeCount: Int

    private let ids: UnsafeMutablePointer<Int32>

    /// Builds the components with union-find over all edges.
    init(graph: RoutingGraph, profile: RoutingProfile) {
        let nodeCount = graph.nodeCount
        self.profile = profile
        self.nodeCount = nodeCount

        // Union-find with path halving and union by size.
        let parent = UnsafeMutablePointer<Int32>.allocate(capacity: nodeCount)
        let size = UnsafeMutablePointer<Int32>.allocate(capacity: nodeCount)
        let hasEdge = UnsafeMutablePointer<Bool>.allocate(capacity: nodeCount)
        for node in 0..<nodeCount {
            parent[node] = Int32(node)
            size[node] = 1
            hasEdge[node] = false
        }
        defer {
            parent.deallocate()
            size.deallocate()
            hasEdge.deallocate()
        }

        @inline(__always)
        func find(_ node: Int) -> Int {
            var current = node
            while Int(parent[current]) != current {
                let grand = parent[Int(parent[current])]
                parent[current] = grand
                current = Int(grand)
            }
            return current
        }

        for edgeID in 0..<graph.edgeCount {
            guard graph.isEdgeUsable(edgeID, profile: profile) else { continue }
            let nodeA = graph.edgeNodeA(edgeID)
            let nodeB = graph.edgeNodeB(edgeID)
            hasEdge[nodeA] = true
            hasEdge[nodeB] = true
            var rootA = find(nodeA)
            var rootB = find(nodeB)
            if rootA == rootB { continue }
            if size[rootA] < size[rootB] { swap(&rootA, &rootB) }
            parent[rootB] = Int32(rootA)
            size[rootA] += size[rootB]
        }

        // Rank roots by size (descending), ties by lowest root ID for determinism.
        var roots: [(root: Int, size: Int)] = []
        var usable = 0
        for node in 0..<nodeCount where hasEdge[node] {
            usable += 1
            if Int(parent[node]) == node { roots.append((node, Int(size[node]))) }
        }
        roots.sort { $0.size != $1.size ? $0.size > $1.size : $0.root < $1.root }
        var rankOfRoot = [Int32](repeating: -1, count: nodeCount)
        for (rank, entry) in roots.enumerated() { rankOfRoot[entry.root] = Int32(rank) }

        let ids = UnsafeMutablePointer<Int32>.allocate(capacity: nodeCount)
        for node in 0..<nodeCount {
            ids[node] = hasEdge[node] ? rankOfRoot[find(node)] : Self.noComponent
        }
        self.ids = ids
        self.count = roots.count
        self.sizes = roots.map(\.size)
        self.usableNodeCount = usable
    }

    deinit { ids.deallocate() }

    /// Component ID of `node`, or `noComponent`.
    @inline(__always)
    public func componentID(ofNode node: Int) -> Int32 {
        precondition(node >= 0 && node < nodeCount, "node id out of range")
        return ids[node]
    }

    /// Unchecked variant for hot loops (the caller guarantees the range).
    @inline(__always)
    func id(_ node: Int) -> Int32 { ids[node] }

    /// Raw ID array for filters; valid as long as this object is alive.
    var idPointer: UnsafePointer<Int32> { UnsafePointer(ids) }

    /// Approximate resident size of the ID array.
    public var allocatedBytes: Int { nodeCount * MemoryLayout<Int32>.stride }
}

extension RoutingGraph {
    /// Whether `profile` can traverse `edgeID` in at least one direction with a
    /// finite cost multiplier (the connectivity predicate for `ProfileComponents`).
    func isEdgeUsable(_ edgeID: Int, profile: RoutingProfile) -> Bool {
        let record = edgeRecordOffset(edgeID)
        let flags = u8(record + OGPXFormat.EdgeOffset.flags)
        guard profile.canTraverse(flags: flags, forward: true) || profile.canTraverse(flags: flags, forward: false)
        else { return false }
        return profile.costMultiplier(
            highwayRaw: u8(record + OGPXFormat.EdgeOffset.highwayClass),
            surfaceRaw: u8(record + OGPXFormat.EdgeOffset.surfaceClass)).isFinite
    }
}

// MARK: - Directed connectivity (strong components)

/// Outcome of a constant-time directed reachability test.
public enum Reachability: Equatable, Sendable {
    /// A route exists (checked by component structure; the search will succeed).
    case guaranteed
    /// No route can exist; the search can be skipped.
    case impossible
    /// The component structure cannot decide; run the search.
    case unknown
}

/// Strongly connected components of the graph restricted to the directed edges
/// a profile can traverse (oneway respected, `onewayBicycleException` honoured).
///
/// - Two nodes in the same strong component can always reach each other, so a
///   snap restricted to one strong component can never produce an unreachable
///   pair.
/// - Different strong components do **not** imply "unreachable" (one may reach
///   the other along a oneway). To still skip hopeless searches, every
///   component is classified relative to the largest component G (id 0): does
///   it reach G, and is it reachable from G? From that, `reachability(from:to:)`
///   proves reachability or unreachability for every pair that involves G, and
///   for pairs where one side's reach is confined to G's descendants or
///   ancestors; only pairs between two small side regions stay `.unknown`.
/// - Profiles that ignore oneway (foot) are symmetric: strong components equal
///   the weak `ProfileComponents` and nothing extra is computed.
///
/// IDs are `0 ..< count` by descending node count (ties: lowest first node
/// index), `-1` for nodes with no usable incident edge. Iterative Tarjan (no
/// recursion). Immutable after `init`.
public final class StrongComponents: @unchecked Sendable {
    public let profile: RoutingProfile
    public let nodeCount: Int
    public let count: Int
    /// Node count per component, descending.
    public let sizes: [Int]
    /// `true` when strong components are the weak components (oneway ignored).
    public let isSymmetric: Bool

    private let weak: ProfileComponents
    private let owned: UnsafeMutablePointer<Int32>?
    /// Per component: bit 0 = reaches component 0, bit 1 = reachable from component 0.
    private let classBits: [UInt8]

    init(graph: RoutingGraph, profile: RoutingProfile, weak: ProfileComponents) {
        self.profile = profile
        self.nodeCount = graph.nodeCount
        self.weak = weak
        guard profile.respectsOneway else {
            isSymmetric = true
            owned = nil
            count = weak.count
            sizes = weak.sizes
            classBits = []
            return
        }
        isSymmetric = false
        let nodeCount = graph.nodeCount

        // Directed usability per edge: bit 0 = nodeA -> nodeB, bit 1 = nodeB -> nodeA.
        var usability = [UInt8](repeating: 0, count: graph.edgeCount)
        for edgeID in 0..<graph.edgeCount {
            let record = graph.edgeRecordOffset(edgeID)
            let flags = graph.u8(record + OGPXFormat.EdgeOffset.flags)
            guard profile.costMultiplier(highwayRaw: graph.u8(record + OGPXFormat.EdgeOffset.highwayClass),
                                         surfaceRaw: graph.u8(record + OGPXFormat.EdgeOffset.surfaceClass)).isFinite
            else { continue }
            var bits: UInt8 = 0
            if profile.canTraverse(flags: flags, forward: true) { bits |= 1 }
            if profile.canTraverse(flags: flags, forward: false) { bits |= 2 }
            usability[edgeID] = bits
        }

        // Iterative Tarjan over directed usable edges.
        var index = [Int32](repeating: -1, count: nodeCount)
        var low = [Int32](repeating: 0, count: nodeCount)
        var onStack = [Bool](repeating: false, count: nodeCount)
        var label = [Int32](repeating: -1, count: nodeCount)
        var stack: [Int32] = []
        var callNode: [Int32] = []
        var callNext: [Int32] = []
        var counter: Int32 = 0
        var rawCount: Int32 = 0
        var rawSizes: [Int] = []

        for root in 0..<nodeCount where weak.id(root) >= 0 && index[root] < 0 {
            index[root] = counter; low[root] = counter; counter += 1
            stack.append(Int32(root)); onStack[root] = true
            callNode.append(Int32(root)); callNext.append(0)
            while let top = callNode.last {
                let v = Int(top)
                let (first, adjacencyCount) = graph.nodeAdjacency(v)
                let position = Int(callNext[callNext.count - 1])
                if position < adjacencyCount {
                    callNext[callNext.count - 1] += 1
                    let edgeID = graph.adjacencyEdge(first + position)
                    let w = graph.adjacencyOther(first + position)
                    if w == v { continue }
                    let forward = graph.edgeNodeA(edgeID) == v
                    guard usability[edgeID] & (forward ? 1 : 2) != 0 else { continue }
                    if index[w] < 0 {
                        index[w] = counter; low[w] = counter; counter += 1
                        stack.append(Int32(w)); onStack[w] = true
                        callNode.append(Int32(w)); callNext.append(0)
                    } else if onStack[w] {
                        low[v] = min(low[v], index[w])
                    }
                } else {
                    if low[v] == index[v] {
                        var size = 0
                        while true {
                            let w = Int(stack.removeLast())
                            onStack[w] = false
                            label[w] = rawCount
                            size += 1
                            if w == v { break }
                        }
                        rawSizes.append(size)
                        rawCount += 1
                    }
                    callNode.removeLast(); callNext.removeLast()
                    if let parent = callNode.last { low[Int(parent)] = min(low[Int(parent)], low[v]) }
                }
            }
        }

        // Rank components: size descending, ties by the lowest node index.
        var firstNode = [Int](repeating: Int.max, count: Int(rawCount))
        for node in 0..<nodeCount where label[node] >= 0 && firstNode[Int(label[node])] == Int.max {
            firstNode[Int(label[node])] = node
        }
        let order = (0..<Int(rawCount)).sorted {
            rawSizes[$0] != rawSizes[$1] ? rawSizes[$0] > rawSizes[$1] : firstNode[$0] < firstNode[$1]
        }
        var rank = [Int32](repeating: -1, count: Int(rawCount))
        for (position, raw) in order.enumerated() { rank[raw] = Int32(position) }
        let ids = UnsafeMutablePointer<Int32>.allocate(capacity: nodeCount)
        for node in 0..<nodeCount { ids[node] = label[node] >= 0 ? rank[Int(label[node])] : -1 }
        owned = ids
        count = Int(rawCount)
        sizes = order.map { rawSizes[$0] }

        // Reach classification relative to component 0: forward BFS = reachable
        // from G, backward BFS = reaches G.
        var bits = [UInt8](repeating: 0, count: Int(rawCount))
        if rawCount > 0 {
            var markedForward = [Bool](repeating: false, count: nodeCount)
            var markedBackward = [Bool](repeating: false, count: nodeCount)
            var queue: [Int32] = []
            for node in 0..<nodeCount where ids[node] == 0 {
                markedForward[node] = true; markedBackward[node] = true; queue.append(Int32(node))
            }
            let seeds = queue
            var head = 0
            while head < queue.count {            // forward: v -> w usable
                let v = Int(queue[head]); head += 1
                let (first, adjacencyCount) = graph.nodeAdjacency(v)
                for position in 0..<adjacencyCount {
                    let edgeID = graph.adjacencyEdge(first + position)
                    let w = graph.adjacencyOther(first + position)
                    guard !markedForward[w], w != v,
                          usability[edgeID] & (graph.edgeNodeA(edgeID) == v ? 1 : 2) != 0 else { continue }
                    markedForward[w] = true; queue.append(Int32(w))
                }
            }
            queue = seeds; head = 0
            while head < queue.count {            // backward: w -> v usable
                let v = Int(queue[head]); head += 1
                let (first, adjacencyCount) = graph.nodeAdjacency(v)
                for position in 0..<adjacencyCount {
                    let edgeID = graph.adjacencyEdge(first + position)
                    let w = graph.adjacencyOther(first + position)
                    guard !markedBackward[w], w != v,
                          usability[edgeID] & (graph.edgeNodeA(edgeID) == w ? 1 : 2) != 0 else { continue }
                    markedBackward[w] = true; queue.append(Int32(w))
                }
            }
            for node in 0..<nodeCount where ids[node] >= 0 {
                let component = Int(ids[node])
                bits[component] = (markedBackward[node] ? 1 : 0) | (markedForward[node] ? 2 : 0)
            }
        }
        classBits = bits
    }

    deinit { owned?.deallocate() }

    /// Strong component ID of `node`, or `ProfileComponents.noComponent`.
    @inline(__always)
    public func componentID(ofNode node: Int) -> Int32 {
        precondition(node >= 0 && node < nodeCount, "node id out of range")
        return id(node)
    }

    @inline(__always)
    func id(_ node: Int) -> Int32 { owned?[node] ?? weak.id(node) }

    var idPointer: UnsafePointer<Int32> { owned.map { UnsafePointer($0) } ?? weak.idPointer }

    /// Directed reachability from `source` to `target` by component structure.
    @inline(__always)
    public func reachability(from source: Int, to target: Int) -> Reachability {
        let a = id(source), b = id(target)
        guard a >= 0, b >= 0 else { return .impossible }
        if a == b { return .guaranteed }
        if isSymmetric { return .impossible }
        if a == 0 { return classBits[Int(b)] & 2 != 0 ? .guaranteed : .impossible }
        if b == 0 { return classBits[Int(a)] & 1 != 0 ? .guaranteed : .impossible }
        let sourceBits = classBits[Int(a)], targetBits = classBits[Int(b)]
        if sourceBits & 1 != 0 && targetBits & 2 != 0 { return .guaranteed }      // source -> G -> target
        if sourceBits & 2 != 0 && targetBits & 2 == 0 { return .impossible }      // source reaches only G's descendants
        if targetBits & 1 != 0 && sourceBits & 1 == 0 { return .impossible }      // only G's ancestors reach target
        return .unknown
    }

    public var allocatedBytes: Int { owned == nil ? 0 : nodeCount * MemoryLayout<Int32>.stride + classBits.count }
}
