import Foundation

// Text mode tests: the single-stroke font, Turkish uppercasing and validation, the single-path traversal
// (against an independent brute force), the matcher input and size model, and the matcher's handling of
// retraces and bent connectors. Uses `expect` from main.swift.

private func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool { abs(a - b) <= tolerance }
private func fp(_ x: Double, _ y: Double) -> FontPoint { FontPoint(x, y) }
/// `expect` for conditions that throw (its parameter is a non-throwing autoclosure).
private func check(_ condition: Bool, _ message: String) { expect(condition, message) }

private let textWords = ["ANKARA", "IZMIR", "ÇAĞLA", "İSTANBUL", "ÖZGÜR", "2026", "ALİ VELİ"]

private struct Edge: Hashable {
    let a: FontPoint, b: FontPoint
    init(_ p: FontPoint, _ q: FontPoint) {
        if (p.x, p.y) <= (q.x, q.y) { a = p; b = q } else { a = q; b = p }
    }
}

private func textError(_ body: () throws -> Void) -> TextShapeError? {
    do { try body(); return nil }
    catch let error as TextShapeError { return error }
    catch { return nil }
}

func runTextShapeTests(quick: Bool) throws {
    print("--- Text mode ---")
    testFontGlyphs()
    testUppercasingAndValidation()
    try testTraversalRules()
    try testTraversalAgainstBruteForce()
    try testTextShapeInput()
    try testTextSizeModel()
    if !quick { try testLongestTextsFit() }
    testRetraceSupport()
    try testTextMatchConfig()
    testBentConnectorScore()
    try testLetterLegibility()
}

// MARK: - Font

private func testFontGlyphs() {
    let expected = Array("ABCÇDEFGĞHIİJKLMNOÖPQRSŞTUÜVWXYZ0123456789-")
    expect(Set(StrokeFont.supportedCharacters) == Set(expected), "font covers A-Z, the Turkish letters, digits and the hyphen")
    expect(StrokeFont.supportedCharacters.count == expected.count, "no character is defined twice")
    expect(StrokeFont.glyph(for: " ") == nil, "the space has no glyph")
    testGlyphShapes()
    expect(StrokeFont.letterSpacing > 0 && StrokeFont.wordSpacing > StrokeFont.letterSpacing, "word spacing is wider")
    print("PASS text font: \(StrokeFont.supportedCharacters.count) glyphs inside their boxes, junctions explicit, parts linked")
}

private func testGlyphShapes() {
    var shapes: [Set<Edge>] = []
    for character in StrokeFont.supportedCharacters {
        let glyph = StrokeFont.glyph(for: character)!
        var edges: [Edge] = []
        var vertices: Set<FontPoint> = []
        for stroke in glyph.strokes {
            expect(stroke.count >= 2, "\(character): a stroke has two points or more")
            for point in stroke {
                expect(point.x >= 0 && point.x <= glyph.width && point.y >= StrokeFont.minimumY && point.y <= StrokeFont.maximumY,
                       "\(character): point (\(point.x), \(point.y)) inside the box")
                expect(near(point.x * 2, (point.x * 2).rounded()) && near(point.y * 2, (point.y * 2).rounded()),
                       "\(character): points on the half grid")
                vertices.insert(point)
            }
            for index in 1..<stroke.count {
                expect(stroke[index] != stroke[index - 1], "\(character): no zero-length segment")
                edges.append(Edge(stroke[index - 1], stroke[index]))
            }
        }
        expect(Set(edges).count == edges.count, "\(character): no segment is drawn twice in the definition")
        // Strokes only meet at shared vertices (otherwise the graph would miss a junction).
        for edge in edges {
            for vertex in vertices where vertex != edge.a && vertex != edge.b {
                let distance = ShapeNormalizer.distanceToSegment(ShapePoint(x: vertex.x, y: vertex.y),
                                                                 ShapePoint(x: edge.a.x, y: edge.a.y),
                                                                 ShapePoint(x: edge.b.x, y: edge.b.y))
                expect(distance > 1e-9, "\(character): vertex (\(vertex.x), \(vertex.y)) lies inside a segment")
            }
        }
        for (i, first) in edges.enumerated() {
            for second in edges[(i + 1)...] {
                expect(!properlyCross(first, second), "\(character): two segments cross without a vertex")
            }
        }
        for link in glyph.links {
            expect(vertices.contains(link.from) && vertices.contains(link.to), "\(character): link ends are stroke vertices")
            expect(link.from.x == link.to.x && link.from != link.to, "\(character): links are vertical, never diagonal")
        }
        // Connected through strokes and links.
        let pairs = edges.map { ($0.a, $0.b) } + glyph.links.map { ($0.from, $0.to) }
        var reached: Set<FontPoint> = [edges[0].a]
        var grew = true
        while grew {
            grew = false
            for (a, b) in pairs where reached.contains(a) != reached.contains(b) {
                reached.insert(a); reached.insert(b); grew = true
            }
        }
        expect(reached == vertices, "\(character): all parts are connected or have a link")
        if character != "-" {
            expect(vertices.contains { $0.y == 0 }, "\(character): has a baseline point for connectors")
        }
        expect(glyph.width >= 2 && glyph.width <= 4, "\(character): advance width")
        shapes.append(Set(edges))
    }
    expect(Set(shapes).count == shapes.count, "every character looks different")
    let diacritics: [(Character, Character)] = [("Ç", "C"), ("Ğ", "G"), ("İ", "I"), ("Ö", "O"), ("Ş", "S"), ("Ü", "U")]
    for (marked, base) in diacritics {
        let markedPoints = Set(StrokeFont.glyph(for: marked)!.strokes.flatMap { $0 })
        let basePoints = Set(StrokeFont.glyph(for: base)!.strokes.flatMap { $0 })
        expect(basePoints.isSubset(of: markedPoints) && markedPoints != basePoints, "\(marked) is \(base) plus a mark")
    }
}

private func properlyCross(_ p: Edge, _ q: Edge) -> Bool {
    func side(_ a: FontPoint, _ b: FontPoint, _ c: FontPoint) -> Double { (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x) }
    return side(p.a, p.b, q.a) * side(p.a, p.b, q.b) < -1e-9 && side(q.a, q.b, p.a) * side(q.a, q.b, p.b) < -1e-9
}

// MARK: - Input

private func testUppercasingAndValidation() {
    expect(TextInput.uppercased("izmir") == "İZMİR", "i uppercases to İ")
    expect(TextInput.uppercased("ışık") == "IŞIK", "ı uppercases to I")
    expect(TextInput.uppercased("çağla öz gül") == "ÇAĞLA ÖZ GÜL", "Turkish letters uppercase")
    do {
        check(try TextInput.normalize("izmir") == "İZMİR", "lowercase i is dotted")
        check(try TextInput.normalize("IZMIR") == "IZMIR", "a typed capital I stays dotless")
        check(try TextInput.normalize("  ali   veli ") == "ALİ VELİ", "outer spaces removed, runs collapsed")
        check(try TextInput.normalize("I\u{307}z") == "İZ", "decomposed İ is composed")
        check(try TextInput.normalize("c\u{327}") == "Ç", "decomposed cedilla is composed")
        check(try TextInput.normalize("34-a") == "34-A", "digits and hyphen")
        check(try TextInput.normalize("abcdefghij") == "ABCDEFGHİJ", "10 characters fit")
        check(try TextInput.normalize("abcdefghijk", maximumLength: 11) == "ABCDEFGHİJK", "the limit is configurable")
    } catch {
        fail("text normalisation threw: \(error)")
    }
    expect(textError { _ = try TextInput.normalize("") } == .emptyText, "empty text")
    expect(textError { _ = try TextInput.normalize("   ") } == .emptyText, "only spaces")
    expect(textError { _ = try TextInput.normalize("a!b?c!") } == .unsupportedCharacters(["!", "?"]),
           "unsupported characters are listed once, in order")
    expect(textError { _ = try TextInput.normalize("hakkâri ß ﬁ") } == .unsupportedCharacters(["â", "ß", "ﬁ"]),
           "no silent replacement of â, ß or ligatures")
    expect(textError { _ = try TextInput.normalize("AB\nC") } == .unsupportedCharacters(["\n"]), "single line only")
    expect(TextShapeError.unsupportedCharacters(["!", "\n"]).description == "Unsupported characters: \"!\", line break.",
           "the message lists the characters")
    expect(textError { _ = try TextInput.normalize("abcdefghijk") } == .tooLong(count: 11, maximum: 10), "11 characters are too many")
    expect(textError { _ = try TextInput.normalize("abcde fghij") } == .tooLong(count: 11, maximum: 10), "spaces count")
    expect(textError { _ = try TextShape("a", connectorWeight: 0.5) } != nil, "connector weight below 1 is rejected")
    print("PASS text input: Turkish uppercasing, rejected characters listed, empty and too long rejected")
}

// MARK: - Traversal

private func checkTraversal(_ path: TextPath, weight: Double = 4) {
    let name = path.text
    let characters = Array(path.text.filter { $0 != " " })
    expect(path.glyphs.map(\.character) == characters, "\(name): one placed glyph per character")
    for index in 1..<max(path.glyphs.count, 1) {
        let previous = path.glyphs[index - 1], current = path.glyphs[index]
        let gap = current.originX - previous.originX - previous.width
        expect(near(gap, StrokeFont.letterSpacing) || near(gap, StrokeFont.wordSpacing), "\(name): spacing between letters")
    }
    var required: [Set<Edge>] = []
    var links: [Set<Edge>] = []
    for placed in path.glyphs {
        let glyph = StrokeFont.glyph(for: placed.character)!
        func moved(_ p: FontPoint) -> FontPoint { fp(p.x + placed.originX, p.y) }
        required.append(Set(glyph.strokes.flatMap { stroke in (1..<stroke.count).map { Edge(moved(stroke[$0 - 1]), moved(stroke[$0])) } }))
        links.append(Set(glyph.links.map { Edge(moved($0.from), moved($0.to)) }))
    }

    var covered = [Set<Edge>](repeating: [], count: path.glyphs.count)
    var linked: Set<Edge> = []
    var letter = 0
    for (index, segment) in path.segments.enumerated() {
        if index > 0 { expect(path.segments[index - 1].to == segment.from, "\(name): the path is continuous at segment \(index)") }
        expect(segment.length > 0, "\(name): no zero-length segment")
        let edge = Edge(segment.from, segment.to)
        guard let owner = segment.glyphIndex else {
            expect(segment.kind == .connector, "\(name): only connectors lie between letters")
            expect(segment.from.x == segment.to.x || segment.from.y == segment.to.y, "\(name): no diagonal between letters")
            expect(segment.from.y == segment.to.y ? segment.from.y == 0 : true, "\(name): horizontal connectors run along the baseline")
            expect(covered[letter] == required[letter], "\(name): a letter is complete before leaving it")
            continue
        }
        expect(owner == letter || owner == letter + 1, "\(name): letters are drawn left to right")
        if owner == letter + 1 {
            expect(covered[letter] == required[letter], "\(name): a letter is complete before the next one")
            letter = owner
        }
        switch segment.kind {
        case .stroke:
            expect(required[owner].contains(edge) && !covered[owner].contains(edge), "\(name): a stroke is first drawn once")
            expect(!segment.isRepeat, "\(name): a first stroke is not a repeat")
            covered[owner].insert(edge)
        case .retrace:
            expect(covered[owner].contains(edge) && segment.isRepeat, "\(name): a retrace walks a drawn stroke")
        case .connector:
            expect(links[owner].contains(edge), "\(name): a connector inside a letter is one of its links")
            expect(segment.isRepeat == linked.contains(edge), "\(name): a link walked again is marked as repeat")
            linked.insert(edge)
        }
    }
    expect(covered == required, "\(name): every stroke is covered")
    expect(linked == links.reduce(into: Set<Edge>()) { $0.formUnion($1) }, "\(name): every part is reached")
    expect(path.segments.first?.glyphIndex == 0, "\(name): starts in the first letter")
    expect(path.segments.last?.glyphIndex == path.glyphs.count - 1, "\(name): ends in the last letter")
    expect(near(path.strokeLength + path.retraceLength + path.connectorLength, path.totalLength, 1e-6), "\(name): lengths add up")
    expect(path.visibleConnectorLength <= path.connectorLength + 1e-9, "\(name): visible connectors are part of the connectors")
}

private func testTraversalRules() throws {
    for character in StrokeFont.supportedCharacters {
        checkTraversal(try TextPathBuilder.path(for: String(character)))
    }
    for word in textWords + ["A-B", "-", "- -", "TİP-1", "ÖÖÖÖÖÖÖÖÖÖ", "ĞĞĞĞĞĞĞĞĞĞ", "F T P"] {
        let path = try TextPathBuilder.path(for: word)
        checkTraversal(path)
        check(try TextPathBuilder.path(for: word) == path, "\(word): same input, same path")
    }
    check(try TextPathBuilder.path(for: " ankara ") == (try TextPathBuilder.path(for: "ANKARA")), "normalised before building")

    let l = try TextPathBuilder.path(for: "L")
    expect(l.start == fp(0, 6) && l.end == fp(4, 0) && near(l.totalLength, 10), "L is drawn from the top to the right end")
    let pair = try TextPathBuilder.path(for: "LL")
    expect(near(pair.visibleConnectorLength, StrokeFont.letterSpacing) && near(pair.retraceLength, 4),
           "LL: the gap is the only connector; the second L retraces its short foot, not its stem")
    let words = try TextPathBuilder.path(for: "L L")
    expect(near(words.visibleConnectorLength, StrokeFont.wordSpacing), "a space widens the connector")
    let loop = try TextPathBuilder.path(for: "O")
    expect(loop.start == loop.end && loop.retraceLength == 0, "O is one loop")
    let dotted = try TextPathBuilder.path(for: "İ")
    expect(dotted.retraceLength == 0 && near(dotted.visibleConnectorLength, 1), "İ links its dot once")
    let hyphen = try TextPathBuilder.path(for: "L-L")
    let bends = hyphen.segments.filter { $0.kind == .connector }
    expect(bends.count == 4 && bends.filter { $0.from.x == $0.to.x }.count == 2,
           "the hyphen is reached along the baseline and straight up, then down and along")
    expect(near(hyphen.visibleConnectorLength, 2 * (StrokeFont.letterSpacing + 3)), "hyphen connector length")
    print("PASS text traversal: every stroke covered, letters left to right, connectors never diagonal, deterministic")
}

/// An independent exact search over the whole word: unit segments (no chain merging), any vertex as start or
/// end, all strokes of all letters covered before moving on.
private func bruteForceCost(_ word: String, weight: Double) -> Double {
    var origin = 0.0
    var letters: [(vertices: [FontPoint], edges: [(Int, Int)], links: [(Int, Int)])] = []
    for character in word {
        let glyph = StrokeFont.glyph(for: character)!
        var vertices: [FontPoint] = []
        func index(_ p: FontPoint) -> Int {
            let moved = fp(p.x + origin, p.y)
            if let found = vertices.firstIndex(of: moved) { return found }
            vertices.append(moved)
            return vertices.count - 1
        }
        var edges: [(Int, Int)] = []
        for stroke in glyph.strokes {
            for i in 1..<stroke.count { edges.append((index(stroke[i - 1]), index(stroke[i]))) }
        }
        let links = glyph.links.map { (index($0.from), index($0.to)) }
        letters.append((vertices, edges, links))
        origin += glyph.width + StrokeFont.letterSpacing
    }
    func attachPoints(_ i: Int) -> [Int] {
        let vertices = letters[i].vertices
        let level = vertices.indices.filter { vertices[$0].y == 0 }
        if !level.isEmpty { return Array(level) }
        return vertices.indices.filter { v in letters[i].edges.filter { $0.0 == v || $0.1 == v }.count == 1 }
    }
    func connectorLength(_ a: FontPoint, _ b: FontPoint, _ y: Double) -> Double { abs(a.y - y) + abs(b.x - a.x) + abs(b.y - y) }

    // Cheapest cost to be at each vertex of the current letter before drawing it.
    var entry = [Double](repeating: 0, count: letters[0].vertices.count)
    var best = Double.infinity
    for (i, letter) in letters.enumerated() {
        let n = letter.vertices.count, edgeBits = letter.edges.count, linkBits = letter.links.count
        expect(edgeBits + linkBits <= 16, "brute force case is small")
        var cost = [Double](repeating: .infinity, count: n << (edgeBits + linkBits))
        var queue: [(Double, Int)] = []
        func push(_ value: Double, _ state: Int) {
            guard value < cost[state] - 1e-9 else { return }
            cost[state] = value
            var low = 0, high = queue.count      // kept sorted, largest first
            while low < high { let mid = (low + high) / 2; if queue[mid].0 > value { low = mid + 1 } else { high = mid } }
            queue.insert((value, state), at: low)
        }
        for v in 0..<n where entry[v].isFinite { push(entry[v], v) }
        while let (value, state) = queue.popLast() {
            guard value <= cost[state] + 1e-9 else { continue }
            let v = state % n, mask = state / n
            func move(_ list: [(Int, Int)], offset: Int, first: (Double) -> Double) {
                for (k, pair) in list.enumerated() {
                    for (from, to) in [(pair.0, pair.1), (pair.1, pair.0)] where from == v {
                        let length = letter.vertices[from].distance(to: letter.vertices[to])
                        let bit = 1 << (k + offset)
                        push(value + (mask & bit != 0 ? length : first(length)), (mask | bit) * n + to)
                    }
                }
            }
            move(letter.edges, offset: 0, first: { _ in 0 })
            move(letter.links, offset: edgeBits, first: { weight * $0 })
        }
        // Leave the letter once every edge is covered.
        var exit = [Double](repeating: .infinity, count: n)
        for state in 0..<cost.count where cost[state].isFinite && (state / n) & ((1 << edgeBits) - 1) == (1 << edgeBits) - 1 {
            exit[state % n] = min(exit[state % n], cost[state])
        }
        if i == letters.count - 1 {
            best = exit.min()!
        } else {
            let next = letters[i + 1]
            entry = [Double](repeating: .infinity, count: next.vertices.count)
            for from in attachPoints(i) {
                for to in attachPoints(i + 1) {
                    let value = exit[from] + weight * connectorLength(letter.vertices[from], next.vertices[to], 0)
                    entry[to] = min(entry[to], value)
                }
            }
        }
    }
    return best
}

private func addedCost(_ path: TextPath, weight: Double) -> Double {
    path.segments.reduce(0) { sum, segment in
        switch segment.kind {
        case .stroke: return sum
        case .retrace: return sum + segment.length
        case .connector: return sum + segment.length * (segment.isRepeat ? 1 : weight)
        }
    }
}

private func testTraversalAgainstBruteForce() throws {
    // Single letters with at most 14 segments plus links, and pairs of small letters.
    var cases = StrokeFont.supportedCharacters.filter { character in
        let glyph = StrokeFont.glyph(for: character)!
        return glyph.strokes.reduce(glyph.links.count) { $0 + $1.count - 1 } <= 14
    }.map(String.init)
    expect(cases.count >= 38, "most letters are small enough for the brute force")
    cases += ["LL", "LT", "TL", "TI", "-L", "L-", "-I-", "İI", "Iİ", "İT", "11", "7L", "IY", "VT", "XV", "AL", "EF", "KH", "ÇT", "ĞI"]
    for weight in [1.0, 4.0, 10.0] {
        for word in cases {
            let path = try TextPathBuilder.path(for: word, connectorWeight: weight)
            let expected = bruteForceCost(word, weight: weight)
            expect(near(addedCost(path, weight: weight), expected, 1e-3),
                   "\(word) (weight \(weight)): added cost \(addedCost(path, weight: weight)), brute force \(expected)")
        }
    }
    print("PASS text traversal optimality: \(cases.count) letters and pairs x 3 weights equal an independent brute force")
}

// MARK: - Matcher input and size

private func testTextShapeInput() throws {
    for word in textWords + ["O", "L-L"] {
        let text = try TextShape(word)
        let shape = text.shape, path = text.path
        let jumps = Set(shape.jumpSegments), retraces = Set(shape.retraceSegments)
        expect(text.segmentGlyphs.count == shape.segmentCount, "\(word): one letter entry per segment")
        expect(jumps.count == path.segments.filter { $0.kind == .connector }.count, "\(word): one jump per connector piece")
        expect(retraces.isDisjoint(with: jumps), "\(word): a retrace is not a connector")
        let xs = shape.points.map(\.x), ys = shape.points.map(\.y)
        expect(near(max(shape.width, shape.height), 1) && near(xs.max()! - xs.min()!, shape.width)
               && near(ys.max()! - ys.min()!, shape.height), "\(word): longest side 1, aspect kept")
        expect(near(xs.max()! + xs.min()!, 0) && near(ys.max()! + ys.min()!, 0), "\(word): centred")
        let side = path.totalLength / shape.totalLength      // grid units per shape unit
        expect(near(shape.drawnLength * side, path.strokeLength + path.retraceLength, 1e-6), "\(word): strokes and retraces are drawn")
        expect(near(shape.connectorLength * side, path.connectorLength, 1e-6), "\(word): connectors are jumps")
        var retraceLength = 0.0
        for index in 0..<shape.segmentCount {
            let length = shape.points[index].distance(to: shape.points[index + 1])
            expect(length > 0, "\(word): no duplicate samples")
            if !jumps.contains(index) {
                expect(length * side <= TextShape.sampleSpacing + 1e-6, "\(word): strokes are sampled densely")
            }
            if retraces.contains(index) { retraceLength += length }
            if text.segmentGlyphs[index] == nil { expect(jumps.contains(index), "\(word): only jumps are between letters") }
        }
        expect(near(retraceLength * side, path.retraceLength, 1e-6), "\(word): retrace segments are marked")
        check(try TextShape(word) == text, "\(word): deterministic")
    }
    for loop in ["D", "O", "0"] { check(try TextShape(loop).shape.isClosed, "\(loop) is a single loop, so a closed shape") }
    let closed = try StrokeFont.supportedCharacters.filter { try TextShape(String($0)).shape.isClosed }
    expect(String(closed) == "DO0", "only D, O and 0 are closed: \(String(closed))")
    check(!(try TextShape("OO").shape.isClosed), "two letters are not closed")
    check(try TextShape("T").shape.turnaroundSamples.count >= 1, "T turns round on the crossbar")
    check(try TextShape("MM").shape.turnaroundSamples.isEmpty, "MM never turns round")
    print("PASS text matcher input: connectors are jumps, retraces marked, normalised, dense samples")
}

private func testTextSizeModel() throws {
    let text = try TextShape("ANKARA")
    let units = text.path.totalLength
    expect(near(text.totalKm(letterHeightMeters: 600), units * 600 / 6 / 1_000), "total length from letter height")
    expect(near(text.letterHeightMeters(totalKm: text.totalKm(letterHeightMeters: 600)), 600), "letter height from total length")
    expect(near(text.minimumRouteKm, units * TextShape.minimumLetterHeightMeters / 6_000), "minimum route")
    let byLength = try text.size(.routeLength(km: 15))
    expect(byLength.totalKm == 15 && byLength.sizing.mode == .routeLength, "route length sizing")
    // Letter height as the matcher will place it: grid units per shape unit are fixed by the shape.
    let perUnit = text.shape.metersPerUnit(for: byLength.sizing)
    expect(near(byLength.letterHeightMeters, 6 / (units / text.shape.totalLength) * perUnit, 1e-6), "letter height matches the shape")
    expect(near(byLength.widthMeters, text.shape.width * perUnit, 1e-6), "width on the ground")
    let byHeight = try text.size(.letterHeight(meters: 600))
    expect(near(byHeight.letterHeightMeters, 600, 1e-6) && near(byHeight.totalKm, units * 0.1, 1e-9), "letter height sizing")
    let atMinimum = try text.size(.routeLength(km: text.minimumRouteKm))
    expect(near(atMinimum.letterHeightMeters, 400, 1e-6), "the minimum itself works")
    guard case let .letterHeightTooSmall(meters, minimum, minimumRouteKm)? = textError({ _ = try text.size(.routeLength(km: 5)) }) else {
        fail("5 km must be too small for ANKARA")
    }
    expect(meters < 400 && minimum == 400 && near(minimumRouteKm, text.minimumRouteKm), "the error says what would work")
    expect(textError { _ = try text.size(.letterHeight(meters: 399)) } != nil, "below the minimum height")
    for request in [TextSizing.routeLength(km: 30.5), .letterHeight(meters: 5_000)] {
        guard case .totalOutOfRange? = textError({ _ = try text.size(request) }) else { fail("above 30 km is rejected: \(request)") }
    }
    for request in [TextSizing.routeLength(km: -1), .routeLength(km: .nan), .letterHeight(meters: 0)] {
        expect(textError { _ = try text.size(request) } != nil, "invalid size rejected: \(request)")
    }
    let short = try TextShape("1")
    let shortSize = try short.size(.routeLength(km: 1))
    expect(short.minimumRouteKm == 1 && shortSize.letterHeightMeters > 400, "the 1 km floor")
    // Every text within the 10-character limit fits; a longer limit can exceed 30 km.
    for character in StrokeFont.supportedCharacters {
        check(try TextShape(String(repeating: String(character), count: 10)).fitsLengthLimit, "10 x \(character) fits 30 km")
    }
    let long = try TextShape(String(repeating: "Ğ", count: 12), maximumLength: 12)
    expect(!long.fitsLengthLimit, "12 x Ğ does not fit")
    guard case let .textDoesNotFit(required, maximum)? = textError({ _ = try long.size(.routeLength(km: 30)) }) else {
        fail("a text that does not fit is reported")
    }
    expect(required > 30 && maximum == 30, "the report names the needed length")
    print("PASS text size model: letter height <-> route length, 1-30 km limit, 400 m minimum, does-not-fit")
}

/// Backs "every text within the 10-character limit fits": every ordered pair of characters repeated five times.
/// Not a proof for all strings; `TextShape.size` checks each actual text.
private func testLongestTextsFit() throws {
    var longest = (units: 0.0, text: "")
    for first in StrokeFont.supportedCharacters {
        for second in StrokeFont.supportedCharacters {
            let text = String(repeating: String([first, second]), count: 5)
            let shape = try TextShape(text)
            expect(shape.fitsLengthLimit, "\(text) fits 30 km")
            if shape.path.totalLength > longest.units { longest = (shape.path.totalLength, shape.path.text) }
        }
    }
    let count = StrokeFont.supportedCharacters.count
    print(String(format: "PASS text length limit: %d alternating 10-character texts fit; longest %@ %.1f units of 450",
                 count * count, longest.text, longest.units))
}

// MARK: - Matcher support

private func testTextMatchConfig() throws {
    var base = ShapeMatchConfig()
    base.workerCount = 3
    base.resultLimit = 2
    let tuned = base.forText
    expect(tuned.routing.waypointSpacingMeters == 160 && tuned.routing.maximumWaypoints == 96, "text waypoints: 160 m, up to 96")
    expect(ShapeRoutingConfig().waypointSpacingMeters == 250 && ShapeRoutingConfig().maximumWaypoints == 48, "drawing waypoints unchanged")
    expect(tuned.routing.connectorDetourCap == ConnectorDetourCap(straightFactor: 3, excessMeters: 1_500)
           && ShapeMatchConfig.textRankingWeight == 8, "text: connector detour cap 3x and 1.5 km, ranking weight 8")
    expect(ShapeRoutingConfig().connectorDetourCap == nil && ShapeMatchConfig().routing.connectorDetourCap == nil,
           "drawings have no connector cap")
    var restored = tuned
    restored.routing.waypointSpacingMeters = base.routing.waypointSpacingMeters
    restored.routing.maximumWaypoints = base.routing.maximumWaypoints
    restored.routing.connectorDetourCap = nil
    expect(restored == base.uncorrected, "nothing else differs from a search without the length correction and the field retry")
    // The cap needs both conditions (routed above 3x the straight distance, and more than 1.5 km longer than it).
    let cap = ShapeMatchConfig.textConnectorDetourCap
    expect(cap.exceeds(routedMeters: 21_400, straightMeters: 598), "the 21.4 km leg between S and T (598 m straight) is rejected")
    expect(!cap.exceeds(routedMeters: 3_000, straightMeters: 1_000), "exactly 3x is allowed")
    expect(!cap.exceeds(routedMeters: 1_800, straightMeters: 300), "6x but exactly 1.5 km longer is allowed")
    expect(cap.exceeds(routedMeters: 1_801, straightMeters: 300), "6x and 1.501 km longer is rejected")
    expect(!cap.exceeds(routedMeters: 1_400, straightMeters: 100), "14x but only 1.3 km longer is allowed")
    expect(!cap.exceeds(routedMeters: 9_000, straightMeters: 4_500), "2x and 4.5 km longer is allowed (far-apart letters)")
    expect(!cap.exceeds(routedMeters: 500, straightMeters: 500), "a straight leg is allowed")
    // On a real word the text settings route through clearly more points.
    let text = try TextShape("ANKARA")
    let length = try text.size(.letterHeight(meters: 500)).totalKm * 1_000
    let drawing = ShapeRouter.waypointIndices(shape: text.shape, totalLengthMeters: length, config: base.routing)
    let dense = ShapeRouter.waypointIndices(shape: text.shape, totalLengthMeters: length, config: tuned.routing)
    expect(dense.indices.count > drawing.indices.count * 5 / 4, "ANKARA: \(dense.indices.count) against \(drawing.indices.count) waypoints")
    print("PASS text matcher settings: denser waypoints and the connector cap only; ANKARA \(drawing.indices.count) -> \(dense.indices.count)")
}

private func testRetraceSupport() {
    // Out along a line and straight back, then up: one intended turn-round at sample 2.
    let points = [(0.0, 0.0), (0.25, 0.0), (0.5, 0.0), (0.25, 0.0), (0.25, 0.25), (0.25, 0.5)].map { ShapePoint(x: $0.0, y: $0.1) }
    var shape = NormalizedShape(points: points, isClosed: false, jumpSegments: [], strokeCount: 1, drawnLength: 1.25,
                                connectorLength: 0, width: 0.5, height: 0.5)
    expect(shape.turnaroundSamples.isEmpty, "without retrace flags (drawings) there is no turn-round")
    let plain = ShapeRouter.waypointIndices(shape: shape, totalLengthMeters: 100, config: ShapeRoutingConfig())
    shape.retraceSegments = [2]
    expect(shape.turnaroundSamples == [2], "the tip of the retrace is a turn-round")
    var config = ShapeRoutingConfig()
    config.minimumWaypoints = 1
    config.maximumWaypoints = 1
    let sparse = ShapeRouter.waypointIndices(shape: shape, totalLengthMeters: 100, config: config)
    expect(sparse.indices.contains(2) && !sparse.mandatory[sparse.indices.firstIndex(of: 2)!],
           "a turn-round is always a waypoint, but not a mandatory one")
    expect(plain.indices == Array(0...5), "default waypoint spacing keeps every sample here")

    // Turn-round positions in the concatenated route, and U-turns not counted there.
    func leg(_ from: Int, _ to: Int, edges: Int) -> RoutedLeg {
        let route = Route(profile: .foot, edges: Array(repeating: RouteEdge(edgeID: 0, forward: true), count: edges), nodes: [0],
                          lengthMeters: 0, cost: 0, points: [], expandedStates: 0)
        return RoutedLeg(fromSample: from, toSample: to, isConnector: false, route: route, straightMeters: 0)
    }
    func waypoint(_ sample: Int, turnaround: Bool) -> ShapeWaypoint {
        ShapeWaypoint(sample: sample, node: 0, mandatory: false, ideal: GeoPoint(latitude: 0, longitude: 0),
                      isTurnaround: turnaround)
    }
    let legs = [leg(0, 2, edges: 3), leg(2, 5, edges: 4)]
    expect(ShapeRouter.turnaroundNodeIndices(legs: legs, waypoints: [waypoint(0, turnaround: false), waypoint(2, turnaround: true),
                                                                     waypoint(5, turnaround: false)]) == [3],
           "the turn-round is the node after the first leg")
    expect(ShapeRouter.turnaroundNodeIndices(legs: legs, waypoints: [waypoint(0, turnaround: false)]).isEmpty, "none for drawings")
    print("PASS text retrace support: turn-round samples, waypoints and route positions; drawings unaffected")
}

/// A connector with a bend (two jump segments in a row, as to a hyphen) must not count as an unmatched stroke.
private func testBentConnectorScore() {
    let shapePoints = [(0.0, 0.0), (1.0, 0.0), (2.0, 0.0), (2.0, 1.0), (3.0, 1.0)].map { ShapePoint(x: $0.0, y: $0.1) }
    let shape = NormalizedShape(points: shapePoints, isClosed: false, jumpSegments: [1, 2], strokeCount: 2, drawnLength: 2,
                                connectorLength: 2, width: 1, height: 1.0 / 3)
    let plane = LocalPlane(origin: GeoPoint(latitude: 41, longitude: 29))
    let meters = shapePoints.map { ShapePoint(x: $0.x * 100, y: $0.y * 100) }
    let legs = (0..<4).map { index in
        let route = Route(profile: .foot, edges: [], nodes: [index], lengthMeters: 100, cost: 100,
                          points: [plane.geo(meters[index]), plane.geo(meters[index + 1])], expandedStates: 0)
        return RoutedLeg(fromSample: index, toSample: index + 1, isConnector: index == 1 || index == 2, route: route,
                         straightMeters: 100)
    }
    let routed = RoutedShape(route: ShapeRouter.concatenate(legs, profile: .foot), legs: legs, waypoints: [], spurs: [],
                             uTurnCount: 0, spurFixes: 0, droppedWaypoints: 0)
    let score = ShapeScorer.score(routed: routed, shape: shape, shapeMeters: meters, plane: plane, config: ShapeScoreConfig())
    expect(score.frechetMeters < 1 && score.hausdorffMeters < 1 && near(score.lengthRatio, 1, 1e-3) && score.score > 99,
           "a route on the shape scores fully with a bent connector (\(score.score))")
    expect(score.strokeDeviations.map(\.fromSample) == [0, 3] && score.strokeDeviations.map(\.toSample) == [1, 4]
           && score.strokeDeviations.allSatisfy { $0.hausdorffMeters < 1 }, "one deviation per stroke, none for the bend")
    print("PASS text bent connector: the bend is not scored as a stroke")
}

// MARK: - Letter legibility

private func testLetterLegibility() throws {
    // Two letters; the dot of İ is a stroke of its own (reached over a link).
    let text = try TextShape("Lİ")
    var strokes: [(from: Int, to: Int, glyph: Int)] = []
    var from = 0
    for jump in text.shape.jumpSegments + [text.shape.segmentCount] {
        if jump > from { strokes.append((from, jump, text.segmentGlyphs[from]!)) }
        from = jump + 1
    }
    expect(strokes.count == 3 && strokes.map(\.glyph) == [0, 1, 1], "L, the stem of İ and its dot")
    func deviation(_ index: Int, mean: Double, hausdorff: Double, weight: Double) -> ShapeStrokeDeviation {
        ShapeStrokeDeviation(fromSample: strokes[index].from, toSample: strokes[index].to, meanDeviationMeters: mean,
                             hausdorffMeters: hausdorff, weightMeters: weight)
    }
    let letters = TextLegibility.letters(of: text, strokes: [deviation(0, mean: 10, hausdorff: 40, weight: 100),
                                                            deviation(1, mean: 20, hausdorff: 60, weight: 300),
                                                            deviation(2, mean: 60, hausdorff: 100, weight: 100)],
                                         placedLetterHeightMeters: 500)
    expect(letters.map(\.character) == ["L", "İ"] && letters.map(\.glyphIndex) == [0, 1], "one entry per letter, in order")
    expect(near(letters[0].meanDeviationRatio, 0.02) && near(letters[0].hausdorffRatio, 0.08), "ratios of the letter height")
    expect(near(letters[1].meanDeviationRatio, 30.0 / 500) && near(letters[1].hausdorffRatio, 0.2),
           "a letter's strokes: weighted mean, largest Hausdorff")
    func letter(_ mean: Double, _ hausdorff: Double) -> LetterLegibility {
        LetterLegibility(glyphIndex: 0, character: "A", meanDeviationRatio: mean, hausdorffRatio: hausdorff)
    }
    let m = TextLegibility.maximumMeanDeviationRatio, h = TextLegibility.maximumHausdorffRatio
    expect(!letter(m, h).exceedsLimits && letter(m + 0.001, h).exceedsLimits && letter(m, h + 0.001).exceedsLimits,
           "flagged beyond either limit")
    expect(TextLegibility.letters(of: text, strokes: [], placedLetterHeightMeters: 500)[0].exceedsLimits,
           "a letter without any measured stroke is flagged")
    print("PASS text letter legibility: stroke deviations grouped by letter, both thresholds apply")
}

// MARK: - Real province

/// One match of a text with retraces and a bent connector on a real province.
func runTextMatchTest(store: BundledProvincePackStore) async throws {
    let province = ShapeMatchProvince(graph: try store.loadGraph(for: "TR-39"))
    let text = try TextShape("T-I")
    let size = try text.size(.letterHeight(meters: 500))
    let matcher = ShapeMatcher(config: ShapeMatchConfig().forText)
    let outcome = try await matcher.match(shape: text.shape, province: province, profile: .foot, size: size.sizing)
    guard case .found = outcome.status, let best = outcome.routes.first else {
        fail("text match in TR-39 found no route: \(outcome.status.summary)")
    }
    expect(best.placedShape.count == text.shape.points.count, "the placed shape keeps every sample")
    expect(best.components.connectorDetour != nil, "connectors are routed and scored as connectors")
    expect(best.components.hausdorffMeters < best.components.shapeSizeMeters / 2, "the bend is not an unmatched stroke")
    // The per-letter numbers are the overall ones split by letter: same largest distance, same weighted mean.
    let letters = TextLegibility.letters(of: text, result: best, letterHeightMeters: size.letterHeightMeters)
    let height = size.letterHeightMeters * best.placement.scale
    expect(letters.map(\.character) == ["T", "-", "I"], "one entry per letter, the hyphen included")
    expect(abs(letters.map(\.hausdorffRatio).max()! * height - best.components.hausdorffMeters) < 1e-6,
           "the largest letter Hausdorff is the overall Hausdorff")
    let strokes = best.components.strokeDeviations
    let mean = strokes.reduce(0) { $0 + $1.meanDeviationMeters * $1.weightMeters } / strokes.reduce(0) { $0 + $1.weightMeters }
    expect(abs(mean - best.components.meanDeviationMeters) < 1e-6, "the stroke deviations combine to the overall mean")
    var single = matcher
    single.config.workerCount = 1
    let again = try await single.match(shape: text.shape, province: province, profile: .foot, size: size.sizing)
    expect(again.routes.map(\.score) == outcome.routes.map(\.score)
           && again.routes.first?.route.points == best.route.points, "text matching is deterministic")
    print(String(format: "PASS text match TR-39: \"T-I\" %.2f km, best score %.1f, %d routes",
                 size.totalKm, best.score, outcome.routes.count))
}

/// The text matcher's settings on a real province (ranking penalty, connector cap, result order and wording).
func runTextMatcherSettingsTests(store: BundledProvincePackStore) async throws {
    let province = ShapeMatchProvince(graph: try store.loadGraph(for: "TR-39"))
    let text = try TextShape("ATA")
    let size = try text.size(.letterHeight(meters: 500))
    let base = ShapeMatchConfig().forText
    let off = try await ShapeMatcher(config: base).match(shape: text.shape, province: province, profile: .foot, size: size.sizing)

    let penalty = TextLegibility.rankingPenalty(for: text, letterHeightMeters: size.letterHeightMeters, weight: 8)
    let penalised = try await ShapeMatcher(config: base).match(shape: text.shape, province: province, profile: .foot, size: size.sizing,
                                                              rankingPenalty: penalty)
    // The results screen keeps the matcher's order even when a lower-ranked route has the higher score, and the weak-routes
    // warning for bicycles looks at the best score, not the first card's (synthetic results made from a real one).
    if let real = off.routes.first {
        func result(rank: Int, score: Double) -> ShapeMatchResult {
            ShapeMatchResult(rank: rank, score: score, components: real.components, route: real.route, placement: real.placement,
                             placedShape: real.placedShape, waypointNodes: real.waypointNodes, componentID: real.componentID,
                             spurFixes: real.spurFixes)
        }
        func results(_ scores: [Double], activity: RoutingActivity, isText: Bool = true) -> MatchResults {
            let request = MatchRequest(provinceCode: "TR-39", provinceName: "Kırklareli", shape: text.shape, activity: activity,
                                       sizing: size.sizing, strokes: [],
                                       text: isText ? TextRequest(shape: text, letterHeightMeters: size.letterHeightMeters) : nil)
            let routes = scores.enumerated().map { result(rank: $0.offset + 1, score: $0.element) }
            return MatchResults(request: request, outcome: ShapeMatchOutcome(status: .found(count: routes.count), routes: routes,
                                                                             diagnostics: ShapeMatchDiagnostics()),
                                elapsedSeconds: 0)
        }
        let inverted = results([54.0, 56.0, 50.0], activity: .cycling)
        expect(inverted.items.map(\.rank) == [1, 2, 3] && inverted.items.map(\.score) == [54.0, 56.0, 50.0],
               "the results keep the matcher's order when rank 2 has the higher score")
        expect(!inverted.showsSparseBicycleWarning, "a bicycle search with a 56 among the routes shows no weak-routes warning")
        expect(results([54.0, 54.5], activity: .cycling).showsSparseBicycleWarning, "all routes below 55: the warning")
        expect(!results([54.0, 56.0], activity: .walking).showsSparseBicycleWarning, "never on foot")
        // The line above the cards: a text always has its own note, a drawing only when the order is not plain score order.
        for scores in [[54.0, 56.0], [56.0, 54.0], [56.0]] {
            expect(results(scores, activity: .running).rankingNoteKey == "results.text.rankingNote", "a text keeps its note (\(scores))")
        }
        for scores in [[54.0, 56.0, 50.0], [60.0, 50.0, 50.1]] {
            expect(results(scores, activity: .running, isText: false).rankingNoteKey == "results.drawing.rankingNote",
                   "a drawing whose cards are not in score order says so (\(scores))")
        }
        for scores in [[56.0, 54.0, 50.0], [56.0, 56.0], [56.0], []] {
            expect(results(scores, activity: .running, isText: false).rankingNoteKey == nil,
                   "a drawing in score order has no note (\(scores))")
        }
    }
    // Text-specific wording: a text search without a route talks about the word and its letters and suggests a shorter word,
    // smaller letters or another province; a drawing keeps its own wording.
    do {
        func empty(_ status: ShapeMatchStatus, isText: Bool) -> MatchResults {
            let request = MatchRequest(provinceCode: "TR-39", provinceName: "Kırklareli", shape: text.shape, activity: .running,
                                       sizing: size.sizing, strokes: [],
                                       text: isText ? TextRequest(shape: text, letterHeightMeters: size.letterHeightMeters) : nil)
            return MatchResults(request: request, outcome: ShapeMatchOutcome(status: status, routes: [], diagnostics: ShapeMatchDiagnostics()),
                                elapsedSeconds: 0)
        }
        let reasons: [ShapeMatchStatus] = [.noSuitableRoute(.noCandidatePlacements), .noSuitableRoute(.noAlignedCandidates),
                                           .noSuitableRoute(.routingFailed), .noSuitableRoute(.belowMinimumScore(best: 34))]
        for status in reasons {
            let word = empty(status, isText: true), drawn = empty(status, isText: false)
            expect(word.isText && !drawn.isText, "isText follows the request")
            expect(word.statusMessage.key == drawn.statusMessage.key + ".text", "the text no-route message for \(status) is the drawing key plus .text")
            expect(UIMessages.message(for: status).key == drawn.statusMessage.key, "the default (drawing) message is unchanged")
        }
        expect(empty(.found(count: 2), isText: true).statusMessage.key == "status.found.many", "found messages are the same for text")
        expect(empty(.shapeTooLarge(requiredMeters: 1, availableMeters: 1), isText: true).statusMessage.key == "status.tooLarge",
               "too large keeps its message for text")
        expect(empty(reasons[3], isText: true).suggestions.map(\.key)
               == ["results.suggestion.text.size", "results.suggestion.text.shorter", "results.suggestion.province"],
               "a word is told to use smaller letters, a shorter word or another province")
        expect(empty(reasons[3], isText: false).suggestions.map(\.key)
               == ["results.suggestion.size", "results.suggestion.simplify", "results.suggestion.province"],
               "a drawing keeps its suggestions")
    }
    // The app's penalty is this one with the default weight; the cap is part of the text settings.
    let appPenalty = TextLegibility.defaultRankingPenalty(for: text, letterHeightMeters: size.letterHeightMeters)
    guard let first = off.routes.first else { fail("ATA found no route with the text settings") }
    expect(near(appPenalty(first.components, first.placement), penalty(first.components, first.placement), 1e-12),
           "the default ranking penalty is the weight-8 penalty")
    expect(appPenalty(first.components, first.placement) >= 0, "the penalty never rewards")
    // The connector cap rejects candidates: with a cap no connector can meet nothing is routed; a cap that no leg
    // reaches changes nothing.
    var tight = base
    tight.routing.connectorDetourCap = ConnectorDetourCap(straightFactor: 0.5, excessMeters: -1)
    let rejected = try await ShapeMatcher(config: tight).match(shape: text.shape, province: province, profile: .foot, size: size.sizing)
    expect(rejected.routes.isEmpty, "a cap that every connector exceeds rejects every candidate")
    expect(rejected.diagnostics.finalistCount > 0 && rejected.diagnostics.routedCount == 0, "rejected after routing, not before")
    var loose = base
    loose.routing.connectorDetourCap = ConnectorDetourCap(straightFactor: 1_000, excessMeters: 1_000_000)
    var none = base
    none.routing.connectorDetourCap = nil
    let withLoose = try await ShapeMatcher(config: loose).match(shape: text.shape, province: province, profile: .foot, size: size.sizing)
    let withNone = try await ShapeMatcher(config: none).match(shape: text.shape, province: province, profile: .foot, size: size.sizing)
    expect(withLoose.routes.map(\.route.points) == withNone.routes.map(\.route.points)
           && withLoose.routes.map(\.score) == withNone.routes.map(\.score), "a cap no leg reaches changes nothing")
    expect(off.routes.map(\.route.points) == withNone.routes.map(\.route.points),
           "the 3x / 1.5 km cap does not touch ATA in TR-39 (no connector is that far round)")
    guard let top = penalised.routes.first else { fail("penalised ATA found no route") }
    let worst = TextLegibility.letters(of: text, result: top, letterHeightMeters: size.letterHeightMeters).map(\.badness).max()!
    expect(near(penalty(top.components, top.placement), 8 * min(worst, 3), 1e-9), "the penalty is weight x capped worst-letter badness")
    expect(penalised.routes.allSatisfy { $0.score == $0.components.score }, "the returned score stays the plain score")
    print(String(format: "PASS text matcher TR-39: penalised ranking %.1f; connector cap, result order, ranking note, text wording", top.score))
}
