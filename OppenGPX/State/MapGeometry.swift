import CoreGraphics
import Foundation

/// Local equirectangular projection for the schematic map: map-plane metres around `origin`,
/// x = east, **y = south** (screen down), so plane points can be drawn without flipping.
public struct MapPlane: Sendable {
    let plane: LocalPlane
    public var origin: GeoPoint { plane.origin }

    public init(origin: GeoPoint) {
        plane = LocalPlane(origin: origin)
    }

    @inline(__always)
    public func point(_ geo: GeoPoint) -> CGPoint {
        let p = plane.point(geo)
        return CGPoint(x: p.x, y: -p.y)
    }

    public func points(_ geo: [GeoPoint]) -> [CGPoint] { geo.map(point) }

    public func geo(_ point: CGPoint) -> GeoPoint {
        plane.geo(ShapePoint(x: point.x, y: -point.y))
    }

    /// Bounding rectangle of a set of points (`.null` when empty).
    public static func bounds(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// Pan and zoom state of the schematic map: `center` is the map-plane point shown in the middle of the view,
/// `scale` is pixels per metre.
public struct MapCamera: Equatable, Sendable {
    public static let minimumScale: CGFloat = 0.0008    // 1.25 km per pixel
    public static let maximumScale: CGFloat = 2.0       // 0.5 m per pixel

    public var center: CGPoint
    public var scale: CGFloat

    public init(center: CGPoint = .zero, scale: CGFloat = 0.01) {
        self.center = center
        self.scale = min(max(scale, Self.minimumScale), Self.maximumScale)
    }

    public var metersPerPixel: CGFloat { 1 / scale }

    /// The camera that fits `bounds` into `size` with `padding` (zoom clamped; a degenerate rectangle centres on its point).
    public static func fitting(_ bounds: CGRect, in size: CGSize, padding: CGFloat) -> MapCamera {
        let availableWidth = max(size.width - 2 * padding, 1), availableHeight = max(size.height - 2 * padding, 1)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard bounds.width > 0 || bounds.height > 0 else { return MapCamera(center: center, scale: 0.2) }
        let scale = min(bounds.width > 0 ? availableWidth / bounds.width : .infinity,
                        bounds.height > 0 ? availableHeight / bounds.height : .infinity)
        return MapCamera(center: center, scale: scale)
    }

    public func viewPoint(_ point: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: (point.x - center.x) * scale + size.width / 2, y: (point.y - center.y) * scale + size.height / 2)
    }

    public func mapPoint(_ view: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: (view.x - size.width / 2) / scale + center.x, y: (view.y - size.height / 2) / scale + center.y)
    }

    /// The map-plane rectangle visible in a view of `size`.
    public func visibleBounds(in size: CGSize) -> CGRect {
        let halfWidth = size.width / 2 / scale, halfHeight = size.height / 2 / scale
        return CGRect(x: center.x - halfWidth, y: center.y - halfHeight, width: halfWidth * 2, height: halfHeight * 2)
    }

    /// Dragging the map by `delta` view points moves the content with the pointer.
    public mutating func pan(byView delta: CGSize) {
        center.x -= delta.width / scale
        center.y -= delta.height / scale
    }

    /// Zooms by `factor`, keeping the map point under `anchor` (view coordinates) where it is.
    public mutating func zoom(by factor: CGFloat, around anchor: CGPoint, in size: CGSize) {
        guard factor.isFinite, factor > 0 else { return }
        let anchorMap = mapPoint(anchor, in: size)
        scale = min(max(scale * factor, Self.minimumScale), Self.maximumScale)
        center = CGPoint(x: anchorMap.x - (anchor.x - size.width / 2) / scale,
                         y: anchorMap.y - (anchor.y - size.height / 2) / scale)
    }
}

/// A polyline with cumulative lengths, to place direction arrows at even spacing.
public struct PolylineMetrics: Sendable {
    public let points: [CGPoint]
    public let cumulative: [Double]
    public var totalLength: Double { cumulative.last ?? 0 }

    public init(points: [CGPoint]) {
        self.points = points
        var sum = 0.0
        var cumulative = [0.0]
        cumulative.reserveCapacity(points.count)
        for index in 1..<max(points.count, 1) {
            sum += Double(hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y))
            cumulative.append(sum)
        }
        self.cumulative = points.isEmpty ? [] : cumulative
    }

    /// The point at `distance` along the line and the heading (radians, map plane, y south) of the segment there.
    public func sample(at distance: Double) -> (point: CGPoint, heading: Double)? {
        guard points.count >= 2, totalLength > 0 else { return nil }
        let clamped = min(max(distance, 0), totalLength)
        var low = 1, high = points.count - 1
        while low < high {
            let mid = (low + high) / 2
            if cumulative[mid] >= clamped { high = mid } else { low = mid + 1 }
        }
        let a = points[low - 1], b = points[low]
        let span = cumulative[low] - cumulative[low - 1]
        let t = span > 0 ? (clamped - cumulative[low - 1]) / span : 0
        return (CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), Double(atan2(b.y - a.y, b.x - a.x)))
    }

    /// Distances for arrows every `spacing` metres, the first half a spacing in (none for a line shorter than `spacing / 2`).
    public func arrowDistances(spacing: Double) -> [Double] {
        guard spacing > 0, totalLength >= spacing / 2 else { return [] }
        return Array(stride(from: spacing / 2, to: totalLength, by: spacing))
    }
}

/// The route and the placed shape of one result in the map plane, plus a small preview (for the result card).
public struct RoutePreview: Sendable {
    public let route: [CGPoint]
    public let shape: [CGPoint]
    public let bounds: CGRect

    /// At most `maxPoints` per curve (even decimation), in plane metres around the route's first point.
    public init(route geoRoute: [GeoPoint], shape geoShape: [GeoPoint], maxPoints: Int = 400) {
        let plane = MapPlane(origin: geoRoute.first ?? geoShape.first ?? GeoPoint(latitude: 0, longitude: 0))
        func decimated(_ points: [CGPoint]) -> [CGPoint] {
            guard points.count > maxPoints else { return points }
            let step = Double(points.count - 1) / Double(maxPoints - 1)
            return (0..<maxPoints).map { points[Int((Double($0) * step).rounded())] }
        }
        route = decimated(plane.points(geoRoute))
        shape = plane.points(geoShape)
        bounds = MapPlane.bounds(of: route + shape)
    }
}
