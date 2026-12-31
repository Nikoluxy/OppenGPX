import Foundation

/// Exhaustive placement search on a `DistanceField`: every ~50 m
/// centre of the component's raster is scored with the same oriented chamfer
/// cost as `ShapeAligner.align`, but by array lookups; the local minima of the
/// resulting cost map (one window of `separation` around each) are the
/// candidates, so the result is distinct places instead of shifted copies.
enum FieldPlacer {
    /// Sample offsets of the shape in cell units for one scale.
    private struct Samples {
        var relative: [Int] = []          // dj * columns + di
        var tangentX: [Float] = []
        var tangentY: [Float] = []
        var minDI = 0, maxDI = 0, minDJ = 0, maxDJ = 0
    }

    private static func samples(field: DistanceField, shapeMeters: [ShapePoint], tangents: [ShapePoint?], scale: Double,
                                stride step: Int) -> Samples {
        var indices = Array(stride(from: 0, to: shapeMeters.count, by: max(1, step)))
        if indices.last != shapeMeters.count - 1 { indices.append(shapeMeters.count - 1) }
        var result = Samples()
        var first = true
        for index in indices {
            // Centre of a cell is at j + 0.5, so the sample cell is j + floor(0.5 + offset / cell).
            let di = Int((0.5 + shapeMeters[index].x * scale / field.cellMeters).rounded(.down))
            let dj = Int((0.5 + shapeMeters[index].y * scale / field.cellMeters).rounded(.down))
            result.relative.append(dj * field.columns + di)
            result.tangentX.append(Float(tangents[index]?.x ?? 0))
            result.tangentY.append(Float(tangents[index]?.y ?? 0))
            if first { result.minDI = di; result.maxDI = di; result.minDJ = dj; result.maxDJ = dj; first = false }
            else {
                result.minDI = min(result.minDI, di); result.maxDI = max(result.maxDI, di)
                result.minDJ = min(result.minDJ, dj); result.maxDJ = max(result.maxDJ, dj)
            }
        }
        return result
    }

    /// Local minima of the cost map for one component and scale.
    static func minima(
        field: DistanceField,
        shapeMeters: [ShapePoint],
        tangents: [ShapePoint?],
        scale: Double,
        snapRadius: Double,
        config: AlignmentConfig,
        separationMeters: Double,
        workers: Int,
        onBand: @escaping @Sendable () -> Void
    ) async throws -> (candidates: [AlignedCandidate], validPlacements: Int) {
        let samples = samples(field: field, shapeMeters: shapeMeters, tangents: tangents, scale: scale, stride: config.sampleStride)
        let iMin = max(0, -samples.minDI), iMax = min(field.columns - 1, field.columns - 1 - samples.maxDI)
        let jMin = max(0, -samples.minDJ), jMax = min(field.rows - 1, field.rows - 1 - samples.maxDJ)
        guard iMin <= iMax, jMin <= jMax else { return ([], 0) }
        let width = iMax - iMin + 1, height = jMax - jMin + 1
        let orientation = Float(config.orientationWeight * snapRadius)
        let snap = Float(snapRadius)
        let allowedMisses = Int(Double(samples.relative.count) * config.maximumMissFraction)
        let bandCount = max(1, min(height, workers * 4))

        // Cost rows, in parallel bands.
        let bands: [(rows: Int, costs: [Double], valid: Int)] = try await ShapeMatcher.parallelMap(
            count: bandCount, workers: workers, makeState: { () -> Void in () },
            work: { _, band in
                let first = jMin + band * height / bandCount, last = jMin + (band + 1) * height / bandCount - 1
                var costs = [Double](repeating: .infinity, count: max(0, last - first + 1) * width)
                var valid = 0
                let count = samples.relative.count
                samples.relative.withUnsafeBufferPointer { relative in
                samples.tangentX.withUnsafeBufferPointer { tx in
                samples.tangentY.withUnsafeBufferPointer { ty in
                DistanceField.directionEast.withUnsafeBufferPointer { east in
                DistanceField.directionNorth.withUnsafeBufferPointer { north in
                    let dist = field.distance, dir = field.direction
                    let step = Float(field.distanceStep)
                    for j in first...max(first, last) where j <= last {
                        for i in iMin...iMax {
                            let base = j * field.columns + i
                            var total: Float = 0
                            var misses = 0
                            var k = 0
                            while k < count {
                                let index = base + relative[k]
                                let q = dist[index]
                                var missed = q == DistanceField.noRoad
                                if !missed {
                                    let d = Float(q) * step
                                    if d > snap { missed = true } else {
                                        let b = Int(dir[index])
                                        total += d + orientation * abs(tx[k] * north[b] - ty[k] * east[b])
                                    }
                                }
                                if missed {
                                    misses += 1
                                    total += snap + orientation
                                    if misses > allowedMisses { break }
                                }
                                k += 1
                            }
                            if misses <= allowedMisses {
                                costs[(j - first) * width + (i - iMin)] = Double(total / Float(count))
                                valid += 1
                            }
                        }
                    }
                } } } } }
                onBand()
                return (max(0, last - first + 1), costs, valid)
            })
        var grid: [Double] = []
        grid.reserveCapacity(width * height)
        var valid = 0
        for band in bands { grid += band.costs; valid += band.valid }
        guard valid > 0 else { return ([], 0) }

        // Deterministic tie-break (plateaus of equal quantised cost), then a square-window minimum filter.
        for index in 0..<grid.count where grid[index].isFinite { grid[index] += Double(index) * 1e-10 }
        let half = max(1, Int(separationMeters / field.cellMeters))
        let windowMin = squareWindowMinimum(grid, width: width, height: height, half: half)
        var candidates: [AlignedCandidate] = []
        for j in 0..<height {
            for i in 0..<width {
                let index = j * width + i
                guard grid[index].isFinite, grid[index] <= windowMin[index] else { continue }
                let x = field.minX + (Double(i + iMin) + 0.5) * field.cellMeters
                let y = field.minY + (Double(j + jMin) + 0.5) * field.cellMeters
                candidates.append(AlignedCandidate(
                    candidate: PlacementCandidate(index: 0, center: field.plane.geo(ShapePoint(x: x, y: y)), scale: scale),
                    componentID: field.component, meanDistanceMeters: grid[index], misses: 0))
            }
        }
        return (candidates, valid)
    }

    /// Minimum over the `(2 half + 1)²` window around every cell (separable, monotonic deque).
    static func squareWindowMinimum(_ values: [Double], width: Int, height: Int, half: Int) -> [Double] {
        func slide(_ source: [Double], count: Int, stride: Int, lines: Int, lineStride: Int) -> [Double] {
            var out = source
            var queue = [Int](repeating: 0, count: count)
            for line in 0..<lines {
                let origin = line * lineStride
                var head = 0, tail = 0
                for position in 0..<(count + half) {
                    if position < count {
                        let value = source[origin + position * stride]
                        while tail > head, source[origin + queue[tail - 1] * stride] >= value { tail -= 1 }
                        queue[tail] = position; tail += 1
                    }
                    let centre = position - half
                    if centre >= 0 {
                        while queue[head] < centre - half { head += 1 }
                        out[origin + centre * stride] = source[origin + queue[head] * stride]
                    }
                }
            }
            return out
        }
        let horizontal = slide(values, count: width, stride: 1, lines: height, lineStride: width)
        return slide(horizontal, count: height, stride: width, lines: width, lineStride: 1)
    }
}
