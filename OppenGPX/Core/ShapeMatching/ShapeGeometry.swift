import Foundation

/// Local equirectangular plane (metres, x east, y north) around an origin.
/// Accurate to well under 0.1% over a few tens of kilometres at Turkish latitudes.
struct LocalPlane: Sendable {
    static let metersPerDegreeLatitude = GeoMath.earthRadiusMeters * .pi / 180.0

    let origin: GeoPoint
    let metersPerDegreeLongitude: Double

    init(origin: GeoPoint) {
        self.origin = origin
        metersPerDegreeLongitude = Self.metersPerDegreeLatitude * cos(origin.latitude * .pi / 180.0)
    }

    @inline(__always)
    func point(_ geo: GeoPoint) -> ShapePoint {
        ShapePoint(x: (geo.longitude - origin.longitude) * metersPerDegreeLongitude,
                   y: (geo.latitude - origin.latitude) * Self.metersPerDegreeLatitude)
    }

    @inline(__always)
    func geo(_ point: ShapePoint) -> GeoPoint {
        GeoPoint(latitude: origin.latitude + point.y / Self.metersPerDegreeLatitude,
                 longitude: origin.longitude + point.x / metersPerDegreeLongitude)
    }
}

/// Planar curve metrics used by the shape scoring (inputs in metres).
enum PlanarGeometry {
    static func length(_ points: [ShapePoint]) -> Double { ShapeNormalizer.pathLength(points) }

    /// Discrete Fréchet distance between two polylines (vertex coupling). O(n·m)
    /// time, O(m) memory. Both curves must be non-empty.
    static func discreteFrechet(_ a: [ShapePoint], _ b: [ShapePoint]) -> Double {
        precondition(!a.isEmpty && !b.isEmpty, "Fréchet distance needs two non-empty curves")
        @inline(__always) func squared(_ p: ShapePoint, _ q: ShapePoint) -> Double {
            let dx = p.x - q.x, dy = p.y - q.y
            return dx * dx + dy * dy
        }
        var previous = [Double](repeating: 0, count: b.count)
        var current = [Double](repeating: 0, count: b.count)
        for i in 0..<a.count {
            for j in 0..<b.count {
                let d = squared(a[i], b[j])
                if i == 0 && j == 0 {
                    current[j] = d
                } else if i == 0 {
                    current[j] = max(current[j - 1], d)
                } else if j == 0 {
                    current[j] = max(previous[0], d)
                } else {
                    current[j] = max(min(previous[j], previous[j - 1], current[j - 1]), d)
                }
            }
            swap(&previous, &current)
        }
        return previous[b.count - 1].squareRoot()
    }

    /// Largest distance from a point of `a` to the polyline `b`.
    static func directedHausdorff(from a: [ShapePoint], to polyline: [ShapePoint]) -> Double {
        guard !a.isEmpty else { return 0 }
        guard polyline.count > 1 else {
            return a.map { $0.distance(to: polyline[0]) }.max() ?? 0
        }
        var worst = 0.0
        for point in a {
            var best = Double.infinity
            for index in 1..<polyline.count {
                best = min(best, ShapeNormalizer.distanceToSegment(point, polyline[index - 1], polyline[index]))
            }
            worst = max(worst, best)
        }
        return worst
    }

    /// Mean distance from the points of `a` to the polyline `b` (each point to its nearest segment). `a` is expected at equal spacing
    /// (`ShapeNormalizer.resample`), so the mean is over arc length; never above `directedHausdorff(from: a, to: b)`.
    static func meanDistance(from a: [ShapePoint], to polyline: [ShapePoint]) -> Double {
        guard !a.isEmpty else { return 0 }
        guard polyline.count > 1 else { return a.map { $0.distance(to: polyline[0]) }.reduce(0, +) / Double(a.count) }
        var sum = 0.0
        for point in a {
            var best = Double.infinity
            for index in 1..<polyline.count {
                best = min(best, ShapeNormalizer.distanceToSegment(point, polyline[index - 1], polyline[index]))
            }
            sum += best
        }
        return sum / Double(a.count)
    }

    /// Two-way mean distance: the average of `meanDistance(from: a, to: b)` and `meanDistance(from: b, to: a)`. Never above the symmetric
    /// Hausdorff distance (each directed mean is at most its directed maximum).
    static func twoWayMeanDistance(_ a: [ShapePoint], _ b: [ShapePoint]) -> Double {
        (meanDistance(from: a, to: b) + meanDistance(from: b, to: a)) / 2
    }

    /// Symmetric Hausdorff distance between two (densely sampled) polylines.
    static func hausdorff(_ a: [ShapePoint], _ b: [ShapePoint]) -> Double {
        max(directedHausdorff(from: a, to: b), directedHausdorff(from: b, to: a))
    }
}
