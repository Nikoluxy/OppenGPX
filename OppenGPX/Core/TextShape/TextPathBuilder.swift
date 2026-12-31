import Foundation

/// Finds the single continuous walk that spells a text with the least added movement.
///
/// Rules: letters are drawn left to right; every stroke is covered. Walking a
/// stroke again costs its length, a connector costs `connectorWeight` times its
/// length (a link already drawn costs its length again). Between two letters the
/// only connector runs from a baseline point of one, along the baseline, to a
/// baseline point of the next (a hyphen, which does not touch the baseline,
/// gets a vertical piece down to it), so there is never a diagonal across a
/// letter. Start (anywhere in the first letter) and end (anywhere in the last)
/// are chosen by the search.
///
/// Per letter this is a rural postman problem on a graph of a few edges, solved
/// exactly with Dijkstra over (vertex, covered strokes, used links); a dynamic
/// programme over the letters then picks the entry and exit points.
public enum TextPathBuilder {
    /// Cost of one unit of new connector relative to one unit of retraced stroke.
    public static let defaultConnectorWeight = 4.0

    public static func path(for rawText: String,
                            maximumLength: Int = TextInput.defaultMaximumLength,
                            connectorWeight: Double = defaultConnectorWeight) throws -> TextPath {
        guard connectorWeight.isFinite, connectorWeight >= 1, connectorWeight <= 1_000 else {
            throw TextShapeError.invalidOptions("connectorWeight must be in 1...1000")
        }
        let text = try TextInput.normalize(rawText, maximumLength: maximumLength)

        // Lay out the letters.
        var glyphs: [PlacedGlyph] = []
        var outlines: [FontGlyph] = []
        var x = 0.0
        var spacing = 0.0
        for character in text {
            if character == " " {
                spacing = StrokeFont.wordSpacing
                continue
            }
            let glyph = StrokeFont.glyph(for: character)!     // normalize() only lets drawable characters through
            x += spacing
            glyphs.append(PlacedGlyph(character: character, originX: x, width: glyph.width))
            outlines.append(glyph)
            x += glyph.width
            spacing = StrokeFont.letterSpacing
        }

        let graphs = glyphs.indices.map { GlyphGraph(glyph: outlines[$0], originX: glyphs[$0].originX) }

        // Dynamic programme over the letters: best cost to leave letter i at vertex `exit`.
        struct Step {
            var cost: Int
            var entry: Int
            var previousExit: Int
        }
        var table: [[Int: Step]] = []
        var searches: [[Int: GlyphSearch]] = []
        for (index, graph) in graphs.enumerated() {
            let entries = index == 0 ? graph.startCandidates : graph.entryPorts
            let exits = index == graphs.count - 1 ? graph.endCandidates : graph.exitPorts
            var row: [Int: Step] = [:]
            var found: [Int: GlyphSearch] = [:]
            for entry in entries {
                var inCost = 0
                var previousExit = -1
                if index > 0 {
                    // Cheapest connector into this entry from any exit of the previous letter.
                    inCost = Int.max
                    for exit in graphs[index - 1].exitPorts {
                        guard let step = table[index - 1][exit] else { continue }
                        let pieces = connector(from: graphs[index - 1].vertices[exit], to: graph.vertices[entry])
                        let cost = step.cost + pieces.reduce(0) { $0 + fixed($1.0.distance(to: $1.1) * connectorWeight) }
                        if cost < inCost { inCost = cost; previousExit = exit }
                    }
                }
                let search = graph.search(from: entry, connectorWeight: connectorWeight)
                found[entry] = search
                for exit in exits {
                    guard let goal = search.goals[exit] else { continue }
                    let cost = inCost + goal.cost
                    if row[exit] == nil || cost < row[exit]!.cost {
                        row[exit] = Step(cost: cost, entry: entry, previousExit: previousExit)
                    }
                }
            }
            table.append(row)
            searches.append(found)
        }

        // Best end, then walk back to the start.
        let last = graphs.count - 1
        var exit = -1
        for candidate in graphs[last].endCandidates {
            guard let step = table[last][candidate] else { continue }
            if exit < 0 || step.cost < table[last][exit]!.cost { exit = candidate }
        }
        precondition(exit >= 0, "every glyph has a covering walk")
        var choices = [(entry: Int, exit: Int)](repeating: (0, 0), count: graphs.count)
        for index in stride(from: last, through: 0, by: -1) {
            let step = table[index][exit]!
            choices[index] = (step.entry, exit)
            exit = step.previousExit
        }

        var segments: [TextPathSegment] = []
        for (index, graph) in graphs.enumerated() {
            if index > 0 {
                let from = graphs[index - 1].vertices[choices[index - 1].exit]
                let to = graph.vertices[choices[index].entry]
                segments += connector(from: from, to: to).map {
                    TextPathSegment(from: $0.0, to: $0.1, kind: .connector, glyphIndex: nil, isRepeat: false)
                }
            }
            segments += searches[index][choices[index].entry]!.walk(to: choices[index].exit, graph: graph, glyphIndex: index)
        }
        return TextPath(text: text, glyphs: glyphs, segments: segments)
    }

    /// The pieces of an inter-letter connector: vertically down to the baseline
    /// if needed, along it, and vertically up to the target if needed.
    static func connector(from: FontPoint, to: FontPoint) -> [(FontPoint, FontPoint)] {
        var points = [from]
        for point in [FontPoint(from.x, 0), FontPoint(to.x, 0), to] where point != points[points.count - 1] {
            points.append(point)
        }
        return (1..<points.count).map { (points[$0 - 1], points[$0]) }
    }

    /// Integer costs make ties exact, so the result is the same on every run.
    static func fixed(_ value: Double) -> Int { Int((value * 1_000_000).rounded()) }
}

// MARK: - Glyph graph

/// A letter as a graph: chains of strokes between "key" vertices (junctions,
/// ends, baseline points and link ends). Turning round in the middle of a chain
/// never helps, so chains are covered as a whole.
struct GlyphGraph {
    struct Chain {
        /// Vertex indices from one key vertex to the other (equal for a loop).
        var vertices: [Int]
        var length: Double
        var from: Int { vertices[0] }
        var to: Int { vertices[vertices.count - 1] }
    }

    var vertices: [FontPoint] = []
    var chains: [Chain] = []
    var links: [(from: Int, to: Int, length: Double)] = []
    /// Vertices where the connector from the previous letter may arrive.
    var entryPorts: [Int] = []
    /// Vertices where the connector to the next letter may leave.
    var exitPorts: [Int] = []
    /// Possible start vertices, in order of preference (leftmost, then highest).
    var startCandidates: [Int] = []
    /// Possible end vertices, in order of preference (rightmost, then lowest).
    var endCandidates: [Int] = []

    init(glyph: FontGlyph, originX: Double) {
        var indices: [FontPoint: Int] = [:]
        func vertex(_ point: FontPoint) -> Int {
            let moved = FontPoint(point.x + originX, point.y)
            if let index = indices[moved] { return index }
            indices[moved] = vertices.count
            vertices.append(moved)
            return vertices.count - 1
        }
        var edges: [(Int, Int)] = []
        for stroke in glyph.strokes {
            for index in 1..<stroke.count { edges.append((vertex(stroke[index - 1]), vertex(stroke[index]))) }
        }
        links = glyph.links.map { (vertex($0.from), vertex($0.to), $0.from.distance(to: $0.to)) }

        var incident = [[Int]](repeating: [], count: vertices.count)
        for (index, edge) in edges.enumerated() {
            incident[edge.0].append(index)
            incident[edge.1].append(index)
        }
        // Connectors attach at the baseline vertices; the hyphen, which does not touch the baseline, at its two ends.
        let baseline = vertices.indices.filter { vertices[$0].y == 0 }
        let ports = baseline.isEmpty ? vertices.indices.filter { incident[$0].count == 1 } : Array(baseline)
        entryPorts = ports
        exitPorts = ports
        var key = Set(ports)
        for index in vertices.indices where incident[index].count != 2 { key.insert(index) }
        for link in links { key.insert(link.from); key.insert(link.to) }

        var used = [Bool](repeating: false, count: edges.count)
        for start in key.sorted() {
            for first in incident[start] where !used[first] {
                var chain = Chain(vertices: [start], length: 0)
                var edge = first
                var here = start
                while true {
                    used[edge] = true
                    let next = edges[edge].0 == here ? edges[edge].1 : edges[edge].0
                    chain.length += vertices[here].distance(to: vertices[next])
                    chain.vertices.append(next)
                    here = next
                    if key.contains(here) { break }
                    edge = incident[here].first { !used[$0] }!
                }
                chains.append(chain)
            }
        }
        precondition(!used.contains(false), "glyph \(glyph.character) has a loop without a key vertex")

        let candidates = key.sorted()
        startCandidates = candidates.sorted {
            let a = vertices[$0], b = vertices[$1]
            return a.x != b.x ? a.x < b.x : a.y > b.y
        }
        endCandidates = candidates.sorted {
            let a = vertices[$0], b = vertices[$1]
            return a.x != b.x ? a.x > b.x : a.y < b.y
        }
        let order = { (a: Int, b: Int) in
            vertices[a].x != vertices[b].x ? vertices[a].x < vertices[b].x : vertices[a].y < vertices[b].y
        }
        entryPorts.sort(by: order)
        exitPorts.sort(by: order)
    }

    /// Cheapest walks from `start` that cover every chain, for every end vertex.
    func search(from start: Int, connectorWeight: Double) -> GlyphSearch {
        let vertexCount = vertices.count
        let fullMask = (1 << chains.count) - 1
        let stateCount = vertexCount << (chains.count + links.count)
        func state(_ vertex: Int, _ covered: Int, _ linked: Int) -> Int {
            (((linked << chains.count) | covered) * vertexCount) + vertex
        }
        var best = [Int](repeating: Int.max, count: stateCount)
        var moves = [Int](repeating: Int.max, count: stateCount)
        var parents = [GlyphSearch.Parent?](repeating: nil, count: stateCount)
        var queue = SearchHeap()
        let origin = state(start, 0, 0)
        best[origin] = 0
        moves[origin] = 0
        queue.push(.init(cost: 0, moves: 0, state: origin))
        var goals: [Int: (cost: Int, state: Int)] = [:]

        while let item = queue.pop() {
            guard item.cost == best[item.state], item.moves == moves[item.state] else { continue }
            let vertex = item.state % vertexCount
            let masks = item.state / vertexCount
            let covered = masks & fullMask
            let linked = masks >> chains.count
            if covered == fullMask, goals[vertex] == nil { goals[vertex] = (item.cost, item.state) }

            func relax(_ next: Int, _ step: Int, _ parent: GlyphSearch.Parent) {
                let cost = item.cost + step
                let count = item.moves + 1
                guard cost < best[next] || (cost == best[next] && count < moves[next]) else { return }
                best[next] = cost
                moves[next] = count
                parents[next] = parent
                queue.push(.init(cost: cost, moves: count, state: next))
            }
            for (index, chain) in chains.enumerated() {
                let bit = 1 << index
                let repeated = covered & bit != 0
                let step = repeated ? TextPathBuilder.fixed(chain.length) : 0
                for reversed in [false, true] {
                    let from = reversed ? chain.to : chain.from
                    let to = reversed ? chain.from : chain.to
                    guard from == vertex else { continue }
                    relax(state(to, covered | bit, linked), step,
                          .init(state: item.state, move: .chain(index, reversed: reversed, repeated: repeated)))
                }
            }
            for (index, link) in links.enumerated() {
                let bit = 1 << index
                let repeated = linked & bit != 0
                let step = TextPathBuilder.fixed(link.length * (repeated ? 1 : connectorWeight))
                for reversed in [false, true] {
                    let from = reversed ? link.to : link.from
                    let to = reversed ? link.from : link.to
                    guard from == vertex else { continue }
                    relax(state(to, covered, linked | bit), step,
                          .init(state: item.state, move: .link(index, reversed: reversed, repeated: repeated)))
                }
            }
        }
        return GlyphSearch(goals: goals, parents: parents)
    }
}

struct GlyphSearch {
    enum Move {
        case chain(Int, reversed: Bool, repeated: Bool)
        case link(Int, reversed: Bool, repeated: Bool)
    }
    struct Parent {
        let state: Int
        let move: Move
    }
    /// Per end vertex: cost and final search state.
    let goals: [Int: (cost: Int, state: Int)]
    let parents: [Parent?]

    func walk(to end: Int, graph: GlyphGraph, glyphIndex: Int) -> [TextPathSegment] {
        var path: [Move] = []
        var state = goals[end]!.state
        while let parent = parents[state] {
            path.append(parent.move)
            state = parent.state
        }
        var segments: [TextPathSegment] = []
        for move in path.reversed() {
            switch move {
            case let .chain(index, reversed, repeated):
                let chain = reversed ? Array(graph.chains[index].vertices.reversed()) : graph.chains[index].vertices
                for position in 1..<chain.count {
                    segments.append(TextPathSegment(from: graph.vertices[chain[position - 1]], to: graph.vertices[chain[position]],
                                                    kind: repeated ? .retrace : .stroke, glyphIndex: glyphIndex,
                                                    isRepeat: repeated))
                }
            case let .link(index, reversed, repeated):
                let link = graph.links[index]
                segments.append(TextPathSegment(from: graph.vertices[reversed ? link.to : link.from],
                                                to: graph.vertices[reversed ? link.from : link.to],
                                                kind: .connector, glyphIndex: glyphIndex, isRepeat: repeated))
            }
        }
        return segments
    }
}

/// Binary heap ordered by (cost, move count, state).
struct SearchHeap {
    struct Item {
        let cost: Int
        let moves: Int
        let state: Int
        func precedes(_ other: Item) -> Bool {
            if cost != other.cost { return cost < other.cost }
            if moves != other.moves { return moves < other.moves }
            return state < other.state
        }
    }
    private var items: [Item] = []

    mutating func push(_ item: Item) {
        items.append(item)
        var child = items.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard items[child].precedes(items[parent]) else { break }
            items.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> Item? {
        guard !items.isEmpty else { return nil }
        items.swapAt(0, items.count - 1)
        let top = items.removeLast()
        var parent = 0
        while true {
            var smallest = parent
            for child in [2 * parent + 1, 2 * parent + 2] where child < items.count && items[child].precedes(items[smallest]) {
                smallest = child
            }
            if smallest == parent { break }
            items.swapAt(parent, smallest)
            parent = smallest
        }
        return top
    }
}
