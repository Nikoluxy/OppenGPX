import Foundation

// Shape tests: drawing normalization, size model, templates.
// Compiled together with main.swift and OppenGPX/Core. Uses `expect` from main.swift.

private func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool { abs(a - b) <= tolerance }
private func pt(_ x: Double, _ y: Double) -> ShapePoint { ShapePoint(x: x, y: y) }

/// Independent arc-length walker used to check the resampler.
private func pointAtArclength(_ points: [ShapePoint], _ target: Double) -> ShapePoint {
    var travelled = 0.0
    for index in 1..<points.count {
        let length = points[index].distance(to: points[index - 1])
        if travelled + length >= target || index == points.count - 1 {
            let t = length > 0 ? min(max((target - travelled) / length, 0), 1) : 0
            let a = points[index - 1], b = points[index]
            return pt(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t)
        }
        travelled += length
    }
    return points[0]
}

private func line(_ a: ShapePoint, _ b: ShapePoint, steps: Int) -> [ShapePoint] {
    (0...steps).map { pt(a.x + (b.x - a.x) * Double($0) / Double(steps), a.y + (b.y - a.y) * Double($0) / Double(steps)) }
}

/// Canvas circle (y down), clockwise on screen, `fraction` of a full turn, starting at the top.
private func circleStroke(fraction: Double = 1, steps: Int = 200, radius: Double = 0.4) -> [ShapePoint] {
    (0...steps).map { index in
        let angle = 2 * Double.pi * fraction * Double(index) / Double(steps)
        return pt(0.5 + radius * sin(angle), 0.5 - radius * cos(angle))
    }
}

private func shapeError(_ strokes: [[ShapePoint]], options: ShapeNormalizationOptions = .drawing) -> ShapeError? {
    do { _ = try ShapeNormalizer.normalize(strokes: strokes, options: options); return nil }
    catch let error as ShapeError { return error }
    catch { return nil }
}

func runShapeMatchingTests() {
    print("--- Shape normalization ---")
    testDuplicates()
    testSimplify()
    testSmoothing()
    testResample()
    testAllocation()
    testClosure()
    testMultiStroke()
    testErrors()
    testOrientationAndAspect()
    testDeterminismAndNoise()
    testSizeModel()
    testTemplates()
    print("PASS shape matching: all normalization, size model and template tests")
}

// MARK: - Steps

private func testDuplicates() {
    let cleaned = ShapeNormalizer.removeDuplicates(
        [pt(0, 0), pt(0.0001, 0), pt(0.5, 0), pt(0.5001, 0), pt(1, 0)], tolerance: 0.001)
    expect(cleaned == [pt(0, 0), pt(0.5, 0), pt(1, 0)], "removeDuplicates drops near-duplicates")
    let tail = ShapeNormalizer.removeDuplicates([pt(0, 0), pt(1, 0), pt(1.0004, 0)], tolerance: 0.001)
    expect(tail == [pt(0, 0), pt(1.0004, 0)], "removeDuplicates keeps the true last point")
    expect(ShapeNormalizer.removeDuplicates([], tolerance: 0.1).isEmpty, "removeDuplicates empty")
    expect(ShapeNormalizer.removeDuplicates([pt(1, 1)], tolerance: 0.1) == [pt(1, 1)], "removeDuplicates single")
    expect(ShapeNormalizer.removeDuplicates([pt(1, 1), pt(1, 1), pt(1, 1)], tolerance: 0) == [pt(1, 1)],
           "removeDuplicates exact duplicates with tolerance 0")
    let touching = ShapeNormalizer.mergeTouchingStrokes(
        [[pt(0, 0), pt(1, 0)], [pt(1.0005, 0), pt(1, 1)], [pt(0.2, 0.9), pt(0.1, 0.9)]], tolerance: 0.001)
    expect(touching.count == 2 && touching[0].count == 3, "mergeTouchingStrokes joins touching strokes only")
    print("PASS duplicates: near-duplicate removal, endpoint kept, touching strokes merged")
}

private func testSimplify() {
    let collinear = line(pt(0, 0), pt(1, 0.5), steps: 50)
    expect(ShapeNormalizer.simplify(collinear, tolerance: 0.001) == [collinear.first!, collinear.last!], "RDP collinear")
    let corner = line(pt(0, 0), pt(1, 0), steps: 30) + line(pt(1, 0), pt(1, 1), steps: 30).dropFirst()
    let simplifiedCorner = ShapeNormalizer.simplify(corner, tolerance: 0.001)
    expect(simplifiedCorner == [pt(0, 0), pt(1, 0), pt(1, 1)], "RDP keeps the corner")
    let jitter = (0...100).map { pt(Double($0) / 100, $0 % 2 == 0 ? 0.002 : -0.002) }
    expect(ShapeNormalizer.simplify(jitter, tolerance: 0.01).count == 2, "RDP removes jitter below tolerance")
    let zigzag = (0...100).map { pt(Double($0) / 100, $0 % 2 == 0 ? 0.05 : -0.05) }
    expect(ShapeNormalizer.simplify(zigzag, tolerance: 0.01).count > 50, "RDP keeps features above tolerance")
    expect(ShapeNormalizer.simplify(jitter, tolerance: 0) == jitter, "RDP tolerance 0 is identity")
    expect(ShapeNormalizer.simplify([pt(0, 0), pt(1, 1)], tolerance: 0.1).count == 2, "RDP two points")
    let loop = line(pt(0, 0), pt(1, 0), steps: 20) + line(pt(1, 0), pt(1, 1), steps: 20).dropFirst()
        + line(pt(1, 1), pt(0, 1), steps: 20).dropFirst() + line(pt(0, 1), pt(0, 0), steps: 20).dropFirst()
    let simplifiedLoop = ShapeNormalizer.simplify(loop, tolerance: 0.001)
    expect(simplifiedLoop.count == 5 && simplifiedLoop.first == simplifiedLoop.last, "RDP loop keeps four corners and closure")
    // Property: every dropped point is within tolerance of the simplified path.
    var rng = SplitMix64(seed: 5)
    var walk = [pt(0, 0)]
    for _ in 0..<400 { walk.append(pt(walk.last!.x + Double.random(in: -0.02...0.03, using: &rng),
                                      walk.last!.y + Double.random(in: -0.02...0.02, using: &rng))) }
    let tolerance = 0.03
    let simplifiedWalk = ShapeNormalizer.simplify(walk, tolerance: tolerance)
    expect(simplifiedWalk.first == walk.first && simplifiedWalk.last == walk.last, "RDP endpoints")
    for point in walk {
        var best = Double.infinity
        for index in 1..<simplifiedWalk.count {
            best = min(best, ShapeNormalizer.distanceToSegment(point, simplifiedWalk[index - 1], simplifiedWalk[index]))
        }
        expect(best <= tolerance + 1e-12, "RDP deviation \(best) exceeds tolerance")
    }
    print("PASS simplify: collinear, corner, jitter, loop, deviation bound (\(walk.count) -> \(simplifiedWalk.count) points)")
}

private func testSmoothing() {
    let zigzag = [pt(0, 0), pt(0.1, 0.1), pt(0.2, 0), pt(0.3, 0.1), pt(0.4, 0)]
    expect(ShapeNormalizer.smooth(zigzag, passes: 0, factor: 0.5, cyclic: false) == zigzag, "smooth 0 passes is identity")
    let smoothed = ShapeNormalizer.smooth(zigzag, passes: 1, factor: 0.5, cyclic: false)
    expect(smoothed.first == zigzag.first && smoothed.last == zigzag.last, "smooth keeps open endpoints")
    expect(near(smoothed[1].y, 0.05) && near(smoothed[2].y, 0.05) && near(smoothed[3].y, 0.05), "smooth 3-point averaging")
    let straight = line(pt(0, 0), pt(1, 1), steps: 10)
    let smoothStraight = ShapeNormalizer.smooth(straight, passes: 3, factor: 0.5, cyclic: false)
    expect(zip(straight, smoothStraight).allSatisfy { near($0.x, $1.x) && near($0.y, $1.y) }, "smooth leaves a straight line")
    expect(ShapeNormalizer.smooth(straight, passes: 2, factor: 0, cyclic: false) == straight, "smooth factor 0 is identity")

    let square = ShapeTemplate.square.strokes[0]
    let dense = ShapeNormalizer.resampleStrokes([square], totalPoints: 200).strokes[0]
    let open = ShapeNormalizer.smooth(dense, passes: 2, factor: 0.5, cyclic: false)
    let cyclic = ShapeNormalizer.smooth(dense, passes: 2, factor: 0.5, cyclic: true)
    expect(cyclic.first == cyclic.last, "cyclic smoothing keeps the loop closed")
    expect(open.first == dense.first && open.last == dense.last, "open smoothing keeps both ends")
    expect(cyclic[0] != dense[0], "cyclic smoothing moves the seam point")
    expect(ShapeNormalizer.pathLength(cyclic) <= ShapeNormalizer.pathLength(dense) + 1e-12, "smoothing never lengthens")
    expect(ShapeNormalizer.pathLength(cyclic) > 0.97 * ShapeNormalizer.pathLength(dense), "smoothing is light")
    print("PASS smoothing: identity, averaging, straight line, endpoints, cyclic seam")
}

private func testResample() {
    let straight = ShapeNormalizer.resample(line(pt(0, 0), pt(1, 0), steps: 7), count: 11)
    expect(straight.count == 11 && straight.first == pt(0, 0) && straight.last == pt(1, 0), "resample count and ends")
    for index in 0..<11 { expect(near(straight[index].x, Double(index) / 10, 1e-12), "resample equal spacing") }

    let lShape = [pt(0, 0), pt(0.6, 0), pt(0.6, 0.4)]            // length 1.0
    let samples = ShapeNormalizer.resample(lShape, count: 21)
    for (index, sample) in samples.enumerated() {
        let expected = pointAtArclength(lShape, Double(index) / 20)
        expect(near(sample.x, expected.x, 1e-12) && near(sample.y, expected.y, 1e-12), "resample arc-length position \(index)")
    }
    expect(ShapeNormalizer.resample([pt(0, 0), pt(1, 0)], count: 2) == [pt(0, 0), pt(1, 0)], "resample two samples")
    expect(ShapeNormalizer.resample([pt(0.3, 0.3), pt(0.3, 0.3)], count: 5).count == 5, "resample zero-length")
    let fine = ShapeNormalizer.resample(ShapeTemplate.square.strokes[0], count: 2_000)
    expect(near(ShapeNormalizer.pathLength(fine), 3.2, 3.2 * 1e-3), "dense resample preserves length")
    print("PASS resample: counts, endpoints, equal spacing, independent arc-length check")
}

private func testAllocation() {
    let counts = ShapeNormalizer.allocateSegments(lengths: [3, 1], total: 94)
    expect(counts.reduce(0, +) == 94 && counts == [71, 23], "allocation sums to total (\(counts))")
    expect(counts[0] > counts[1] * 2, "allocation proportional to length")
    let tiny = ShapeNormalizer.allocateSegments(lengths: [1, 0.0001, 1], total: 10)
    expect(tiny.min()! >= 1 && tiny.reduce(0, +) == 10, "allocation gives every stroke a segment")
    expect(ShapeNormalizer.allocateSegments(lengths: [1, 1, 1], total: 9) == [3, 3, 3], "allocation equal lengths")
    expect(ShapeNormalizer.allocateSegments(lengths: [1, 1, 1], total: 10) == [4, 3, 3], "allocation ties go to lower index")
    expect(ShapeNormalizer.allocateSegments(lengths: [0, 0], total: 5).reduce(0, +) == 5, "allocation zero lengths")
    for total in 6...40 {
        let result = ShapeNormalizer.allocateSegments(lengths: [5, 2, 0.01, 7], total: total)
        expect(result.reduce(0, +) == total && result.allSatisfy { $0 >= 1 }, "allocation invariant for total \(total)")
    }
    print("PASS allocation: sums, minimum 1, proportional, deterministic ties")
}

// MARK: - Closure

private func testClosure() {
    let full = try! ShapeNormalizer.normalize(strokes: [circleStroke(fraction: 1)])
    expect(full.isClosed && full.points.first == full.points.last && full.points.count == 96, "full circle closes")
    let almost = try! ShapeNormalizer.normalize(strokes: [circleStroke(fraction: 0.98)])
    expect(almost.isClosed && almost.points.first == almost.points.last, "98% circle closes")
    let arc = try! ShapeNormalizer.normalize(strokes: [circleStroke(fraction: 0.85)])
    expect(!arc.isClosed && arc.points.first != arc.points.last, "85% arc stays open")
    var loose = ShapeNormalizationOptions.drawing
    loose.closureGapRatio = 0.5
    expect(try! ShapeNormalizer.normalize(strokes: [circleStroke(fraction: 0.85)], options: loose).isClosed,
           "closure threshold is configurable")
    var strict = ShapeNormalizationOptions.drawing
    strict.closureGapRatio = 0.0
    let nearlyClosed = try! ShapeNormalizer.normalize(strokes: [circleStroke(fraction: 0.99)], options: strict)
    expect(!nearlyClosed.isClosed, "closureGapRatio 0 only accepts exact closure")
    let straight = try! ShapeNormalizer.normalize(strokes: [line(pt(0.1, 0.1), pt(0.9, 0.8), steps: 30)])
    expect(!straight.isClosed, "a line is open")
    // Threshold scales with the drawing: the same shape drawn at 10% size is still closed.
    let small = circleStroke(fraction: 0.98).map { pt(0.5 + ($0.x - 0.5) * 0.1, 0.5 + ($0.y - 0.5) * 0.1) }
    expect(try! ShapeNormalizer.normalize(strokes: [small]).isClosed, "closure is relative to shape size")
    // Closure across two strokes (two half circles).
    let half1 = Array(circleStroke(fraction: 1, steps: 200)[0...100])
    let half2 = Array(circleStroke(fraction: 1, steps: 200)[101...200])
    let twoHalves = try! ShapeNormalizer.normalize(strokes: [half1, half2])
    expect(twoHalves.isClosed && twoHalves.points.first == twoHalves.points.last, "closed across strokes")
    print("PASS closure: full/near/open arcs, threshold option, relative to size, multi-stroke")
}

// MARK: - Multi-stroke

private func testMultiStroke() {
    let top = line(pt(0.1, 0.2), pt(0.9, 0.2), steps: 20)
    let bottom = line(pt(0.1, 0.8), pt(0.9, 0.8), steps: 20)
    let two = try! ShapeNormalizer.normalize(strokes: [top, bottom])
    expect(two.strokeCount == 2 && two.points.count == 96, "two strokes: count")
    expect(two.jumpSegments == [47], "two equal strokes: jump after the first stroke's 48 points (got \(two.jumpSegments))")
    expect(two.isJump(segment: 47) && !two.isJump(segment: 46), "isJump")
    expect(near(two.drawnLength, 2.0, 1e-9), "drawn length excludes the connector (\(two.drawnLength))")
    expect(near(two.connectorLength, 1.25, 1e-9), "connector length (\(two.connectorLength))")
    expect(near(two.totalLength, two.drawnLength + two.connectorLength), "total length")
    expect(!two.isClosed, "two parallel lines are open")
    // Order: the shape starts at the first stroke's start (top-left in canvas = north-west).
    expect(two.points[0].x < 0 && two.points[0].y > 0, "first stroke first")
    expect(two.points[95].x > 0 && two.points[95].y < 0, "last stroke last")
    // Reversed drawing order reverses where the shape starts.
    let reversed = try! ShapeNormalizer.normalize(strokes: [bottom, top])
    expect(reversed.points[0].y < 0, "drawing order is kept")

    let long = line(pt(0.1, 0.2), pt(0.9, 0.2), steps: 20)
    let short = line(pt(0.1, 0.8), pt(0.3, 0.8), steps: 5)
    let unequal = try! ShapeNormalizer.normalize(strokes: [long, short])
    let spacing = unequal.drawnLength / Double(unequal.segmentCount - 1)
    expect(unequal.jumpSegments.count == 1 && unequal.jumpSegments[0] > 60, "long stroke gets most samples")
    for index in 0..<unequal.segmentCount where !unequal.isJump(segment: index) {
        expect(near(unequal.points[index].distance(to: unequal.points[index + 1]), spacing, spacing * 0.2),
               "spacing roughly equal across strokes")
    }

    let three = try! ShapeNormalizer.normalize(strokes: [top, bottom, line(pt(0.5, 0.3), pt(0.5, 0.7), steps: 10)])
    expect(three.strokeCount == 3 && three.jumpSegments.count == 2 && three.jumpSegments[0] < three.jumpSegments[1]
           && three.points.count == 96, "three strokes")

    let touching = try! ShapeNormalizer.normalize(strokes: [
        line(pt(0.1, 0.1), pt(0.9, 0.1), steps: 10), line(pt(0.9005, 0.1), pt(0.9, 0.9), steps: 10)])
    expect(touching.strokeCount == 1 && touching.jumpSegments.isEmpty, "touching strokes merge without a jump")

    let withTap = try! ShapeNormalizer.normalize(strokes: [top, [pt(0.5, 0.5)], bottom])
    expect(withTap.strokeCount == 2 && withTap.jumpSegments == [47], "single-point strokes are ignored")

    var tooMany: [[ShapePoint]] = []
    for index in 0..<49 { tooMany.append([pt(0.05 + 0.019 * Double(index), 0.2), pt(0.05 + 0.019 * Double(index), 0.3)]) }
    expect(shapeError(tooMany) == .tooManyStrokes(count: 49, maximum: 48), "too many strokes")
    expect(try! ShapeNormalizer.normalize(strokes: Array(tooMany.prefix(48))).strokeCount == 48, "48 strokes still fit")
    print("PASS multi-stroke: jumps, drawn/connector lengths, order, merging, taps, stroke limit")
}

// MARK: - Errors

private func testErrors() {
    expect(shapeError([]) == .emptyDrawing, "no strokes")
    expect(shapeError([[]]) == .emptyDrawing, "empty stroke")
    expect(shapeError([[], []]) == .emptyDrawing, "empty strokes")
    expect(shapeError([[pt(.nan, 0.5), pt(0.2, 0.2), pt(0.8, 0.8)]]) == .invalidPoint, "NaN")
    expect(shapeError([[pt(0.1, 0.1), pt(.infinity, 0.2), pt(0.8, 0.8)]]) == .invalidPoint, "infinity")
    if case .degenerateSize? = shapeError([[pt(0.5, 0.5)]]) {} else { fail("single point must be degenerate") }
    if case .degenerateSize? = shapeError([(0..<20).map { pt(0.5 + Double($0) * 0.0002, 0.5) }]) {} else {
        fail("tiny cluster must be degenerate")
    }
    expect(shapeError([[pt(0.5, 0.5), pt(0.5, 0.5), pt(0.5, 0.5)]]) != nil, "identical points rejected")
    expect(shapeError([[pt(0.1, 0.5), pt(0.9, 0.5)]]) == .tooFewPoints(found: 2, required: 3), "two points")
    expect(shapeError([[pt(0.1, 0.5), pt(0.1001, 0.5), pt(0.9, 0.5)]]) == .tooFewPoints(found: 2, required: 3),
           "duplicates do not count as points")
    expect(shapeError([[pt(0.1, 0.5), pt(0.5, 0.9), pt(0.9, 0.5)]]) == nil, "three points are enough")
    var bad = ShapeNormalizationOptions.drawing
    bad.sampleCount = 4
    expect({ if case .invalidOptions? = shapeError([circleStroke()], options: bad) { return true } else { return false } }(),
           "sampleCount too small")
    bad.sampleCount = 5_000
    expect({ if case .invalidOptions? = shapeError([circleStroke()], options: bad) { return true } else { return false } }(),
           "sampleCount too large")
    bad = .drawing
    bad.closureGapRatio = -1
    expect({ if case .invalidOptions? = shapeError([circleStroke()], options: bad) { return true } else { return false } }(),
           "closure ratio invalid")
    expect(!ShapeError.emptyDrawing.description.isEmpty && !ShapeError.targetOutOfRange(99).description.isEmpty,
           "errors have descriptions")
    print("PASS errors: empty, non-finite, degenerate, too few points, invalid options")
}

// MARK: - Orientation, aspect, determinism

private func testOrientationAndAspect() {
    let rectangle = line(pt(0.1, 0.4), pt(0.9, 0.4), steps: 40) + line(pt(0.9, 0.4), pt(0.9, 0.6), steps: 10).dropFirst()
        + line(pt(0.9, 0.6), pt(0.1, 0.6), steps: 40).dropFirst() + line(pt(0.1, 0.6), pt(0.1, 0.4), steps: 10).dropFirst()
    var options = ShapeNormalizationOptions.drawing
    options.sampleCount = 400          // dense: corner cutting stays below 1%
    let wide = try! ShapeNormalizer.normalize(strokes: [rectangle], options: options)
    expect(near(max(wide.width, wide.height), 1.0, 1e-12), "longest side is exactly 1")
    expect(near(wide.height / wide.width, 0.25, 0.01), "aspect ratio kept (\(wide.height / wide.width))")
    let xs = wide.points.map(\.x), ys = wide.points.map(\.y)
    expect(near(xs.min()! + xs.max()!, 0, 1e-12) && near(ys.min()! + ys.max()!, 0, 1e-12), "bounding box centred")
    let tall = try! ShapeNormalizer.normalize(strokes: [rectangle.map { pt($0.y, $0.x) }], options: options)
    expect(near(tall.height, 1.0, 1e-12) && near(tall.width / tall.height, 0.25, 0.01), "tall aspect ratio kept")

    let rising = try! ShapeNormalizer.normalize(strokes: [line(pt(0.1, 0.9), pt(0.9, 0.1), steps: 20)])
    expect(rising.points[0].x < 0 && rising.points[0].y < 0 && rising.points[95].x > 0 && rising.points[95].y > 0,
           "canvas y is flipped: drawing upwards moves north")
    // Scale and position invariance.
    // (A symmetric circle would make RDP pick pivots by float noise, so use an asymmetric blob.)
    let blob: [ShapePoint] = (0...240).map { index in
        let angle = 2 * Double.pi * Double(index) / 240
        let radius = 0.3 + 0.08 * sin(3 * angle + 0.4) + 0.05 * cos(angle)
        return pt(0.5 + radius * sin(angle), 0.5 - radius * cos(angle))
    }
    let moved = try! ShapeNormalizer.normalize(strokes: [blob.map { pt($0.x * 0.25 + 0.5, $0.y * 0.25 + 0.125) }])
    let base = try! ShapeNormalizer.normalize(strokes: [blob])
    expect(moved.points.count == base.points.count, "invariance: count")
    for (a, b) in zip(moved.points, base.points) { expect(near(a.x, b.x, 1e-9) && near(a.y, b.y, 1e-9), "position/scale invariance") }
    print("PASS aspect and orientation: longest side 1, ratio kept, centred, y flipped, scale-invariant")
}

private func testDeterminismAndNoise() {
    var rng = SplitMix64(seed: 11)
    var jittered: [ShapePoint] = []
    for point in circleStroke(fraction: 1.02, steps: 400) {
        jittered.append(pt(point.x + Double.random(in: -0.003...0.003, using: &rng),
                           point.y + Double.random(in: -0.003...0.003, using: &rng)))
        if Int.random(in: 0..<5, using: &rng) == 0 { jittered.append(jittered.last!) }       // stutter
    }
    let first = try! ShapeNormalizer.normalize(strokes: [jittered])
    let second = try! ShapeNormalizer.normalize(strokes: [jittered])
    expect(first == second, "normalization is deterministic")
    expect(first.isClosed && first.points.count == 96 && first.points.first == first.points.last, "noisy circle closes")
    expect(near(first.drawnLength, Double.pi, Double.pi * 0.04), "noisy circle length ≈ π (\(first.drawnLength))")
    for point in first.points { expect(near(point.distance(to: ShapePoint(x: 0, y: 0)), 0.5, 0.025), "noisy circle stays round") }
    var custom = ShapeNormalizationOptions.drawing
    custom.sampleCount = 200
    expect(try! ShapeNormalizer.normalize(strokes: [jittered], options: custom).points.count == 200, "configurable sample count")
    custom.sampleCount = 8
    expect(try! ShapeNormalizer.normalize(strokes: [jittered], options: custom).points.count == 8, "minimum sample count")
    print("PASS noisy hand-drawn circle: deterministic, closed, round, configurable samples")
}

// MARK: - Size model

private func testSizeModel() {
    expect(ShapeSizing.default.mode == .routeLength && ShapeSizing.default.targetKm == 5, "default sizing")
    expect((try? ShapeSizing()) == ShapeSizing.default, "init defaults equal the default")
    for km in [0.99, 30.01, 0, -3, .nan, .infinity] {
        do { _ = try ShapeSizing(targetKm: km); fail("target \(km) must be rejected") }
        catch let error as ShapeError { if case .targetOutOfRange = error {} else { fail("wrong error") } }
        catch { fail("wrong error type") }
    }
    expect((try? ShapeSizing(targetKm: 1)) != nil && (try? ShapeSizing(targetKm: 30)) != nil, "range bounds are inclusive")
    expect(ShapeSizing.default.targetMeters == 5_000, "targetMeters")

    for template in ShapeTemplate.allCases {
        let shape = try! template.normalizedShape()
        for km in [1.0, 5.0, 12.5, 30.0] {
            let routeLength = try! ShapeSizing(mode: .routeLength, targetKm: km)
            let scaled = shape.scaledPoints(sizing: routeLength)
            expect(near(ShapeNormalizer.pathLength(scaled), km * 1_000, 1e-6 * km * 1_000),
                   "\(template) routeLength \(km) km: got \(ShapeNormalizer.pathLength(scaled))")
            expect(near(shape.drawnLengthMeters(sizing: routeLength), km * 1_000, 1e-6 * km * 1_000), "drawnLengthMeters")

            let box = try! ShapeSizing(mode: .boundingBox, targetKm: km)
            let boxed = shape.scaledPoints(sizing: box)
            let width = boxed.map(\.x).max()! - boxed.map(\.x).min()!
            let height = boxed.map(\.y).max()! - boxed.map(\.y).min()!
            expect(near(max(width, height), km * 1_000, 1e-6 * km * 1_000), "\(template) bounding box \(km) km")
        }
        // Scale variations ±10% are linear.
        let sizing = ShapeSizing.default
        let base = shape.scaledPoints(sizing: sizing), big = shape.scaledPoints(sizing: sizing, scale: 1.1)
        expect(near(ShapeNormalizer.pathLength(big), 1.1 * ShapeNormalizer.pathLength(base), 1e-6), "scale 1.1 linear")
        expect(near(shape.metersPerUnit(for: sizing, scale: 0.9), 0.9 * shape.metersPerUnit(for: sizing), 1e-9), "scale 0.9 linear")
    }
    // routeLength includes the connectors between strokes; boundingBox covers all strokes.
    let two = try! ShapeNormalizer.normalize(strokes: [line(pt(0.1, 0.2), pt(0.9, 0.2), steps: 10),
                                                        line(pt(0.1, 0.8), pt(0.9, 0.8), steps: 10)])
    let sizing = try! ShapeSizing(mode: .routeLength, targetKm: 4)
    expect(near(two.totalLengthMeters(sizing: sizing), 4_000, 1e-6), "routeLength counts connectors too")
    expect(near(ShapeNormalizer.pathLength(two.scaledPoints(sizing: sizing)), 4_000, 1e-6), "scaled polyline length = target")
    expect(near(two.metersPerUnit(for: sizing), 4_000 / 3.25, 1e-6), "two unit strokes + 1.25 connector -> 1230.8 m/unit")
    expect(near(two.drawnLengthMeters(sizing: sizing), 2 * 4_000 / 3.25, 1e-6), "drawn part is 2 of 3.25 units")
    let boxSizing = try! ShapeSizing(mode: .boundingBox, targetKm: 4)
    expect(near(two.metersPerUnit(for: boxSizing), 4_000, 1e-6), "bounding box: longest side is 1 unit")
    print("PASS size model: range 1-30 km, routeLength (connectors included), boundingBox, scale variations")
}

// MARK: - Templates

private func testTemplates() {
    var shapes: [ShapeTemplate: NormalizedShape] = [:]
    for template in ShapeTemplate.allCases {
        let shape = try! template.normalizedShape()
        shapes[template] = shape
        expect(shape.isClosed && shape.points.count == 96 && shape.points.first == shape.points.last, "\(template) closed, 96 points")
        expect(shape.strokeCount == 1 && shape.jumpSegments.isEmpty, "\(template) single stroke")
        expect(near(max(shape.width, shape.height), 1, 1e-12), "\(template) longest side 1")
        expect(shape.signedArea < 0, "\(template) runs clockwise (area \(shape.signedArea))")
        // Equal arc spacing: on straight stretches the chord equals the arc spacing
        // (the maximum chord); only chords across corners are shorter. Smooth
        // outlines (circle, heart) have nearly equal chords everywhere.
        let chords = (0..<shape.segmentCount).map { shape.points[$0].distance(to: shape.points[$0 + 1]) }
        let longest = chords.max()!
        if template == .circle {
            expect(chords.min()! >= 0.99 * longest, "circle chords nearly equal (\(chords.min()! / longest))")
        } else if template == .heart {
            // Curved, with a cusp (cleft) and a tip where a chord can cut the corner.
            let nearlyEqual = chords.filter { $0 >= 0.97 * longest }.count
            expect(Double(nearlyEqual) >= 0.9 * Double(chords.count), "heart chords nearly equal (\(nearlyEqual)/\(chords.count))")
        } else {
            let equal = chords.filter { $0 >= longest * (1 - 1e-6) }.count
            expect(Double(equal) >= 0.75 * Double(chords.count), "\(template) straight stretches equally spaced (\(equal)/\(chords.count))")
        }
        // Length close to the exact outline (corner cutting only).
        let source = template.strokes[0]
        let exact = ShapeNormalizer.pathLength(source) / ShapeNormalizer.longestSide(of: source)
        // Corner cutting shortens the path but also the bounding box, so units can grow a little.
        expect(shape.drawnLength <= exact * 1.05 && shape.drawnLength >= exact * 0.97,
               "\(template) length \(shape.drawnLength) vs exact \(exact)")
        // Start at the top (x ≈ 0, y > 0).
        expect((template == .square || near(shape.points[0].x, 0, 0.02)) && shape.points[0].y > 0.2, "\(template) starts at the top")
        // Finer sampling keeps the shape.
        let fine = try! template.normalizedShape(sampleCount: 300)
        expect(fine.points.count == 300 && abs(fine.drawnLength - exact) <= abs(shape.drawnLength - exact) + 1e-9,
               "\(template) 300 samples are at least as faithful as 96")
        let coarse = try! template.normalizedShape(sampleCount: 24)
        expect(coarse.points.count == 24, "\(template) 24 samples")
    }
    let circle = shapes[.circle]!, square = shapes[.square]!, triangle = shapes[.triangle]!
    expect(near(circle.width, circle.height, 0.001), "circle is round")
    expect(near(circle.drawnLength, Double.pi, 0.003), "circle length π (\(circle.drawnLength))")
    expect(near(square.width / square.height, 1, 0.02), "square is square")
    expect(near(square.drawnLength, 4, 0.12), "square perimeter 4 (\(square.drawnLength))")
    expect(near(triangle.height / triangle.width, 3.0.squareRoot() / 2, 0.02), "triangle is equilateral (\(triangle.height / triangle.width))")
    expect(triangle.points.map(\.y).max()! > 0 && abs(triangle.points[0].x) < 0.02, "triangle apex up")
    let star = shapes[.star]!, heart = shapes[.heart]!
    expect(star.width > 0.99 && star.height / star.width > 0.9 && star.height / star.width < 1.0, "star proportions (\(star.height / star.width))")
    expect(heart.width > 0.99 && heart.height < 1.0 && heart.height > 0.8, "heart proportions (\(heart.height))")
    expect(heart.points[0].y > 0.2 && heart.points.map(\.y).min()! < -0.4, "heart: cleft at top, tip at bottom")
    // All five are distinct.
    let all = ShapeTemplate.allCases.map { shapes[$0]!.points }
    for i in 0..<all.count { for j in (i + 1)..<all.count { expect(all[i] != all[j], "templates must differ") } }
    // Deterministic.
    for template in ShapeTemplate.allCases { expect(try! template.normalizedShape() == shapes[template]!, "\(template) deterministic") }
    expect({ do { _ = try ShapeTemplate.circle.normalizedShape(sampleCount: 3); return false } catch { return true } }(),
           "template with invalid sample count throws")
    print("PASS templates: heart, circle, square, triangle, star (closed, clockwise, equal spacing, proportions)")
}
