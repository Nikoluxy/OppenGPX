import CoreGraphics
import Foundation

/// One province outline in the overview map's plane: polygons -> rings -> points. The first ring of
/// a polygon is the outer boundary, the others are holes. The plane is x = east, y = **south**
/// (screen-down), in degrees of latitude (longitude is scaled by cos of the reference latitude).
public struct ProvinceOutline: Sendable, Equatable {
    public let code: String
    public let polygons: [[[CGPoint]]]
    public let bounds: CGRect

    public init(code: String, polygons: [[[CGPoint]]]) {
        self.code = code
        self.polygons = polygons
        var minX = CGFloat.infinity, minY = CGFloat.infinity
        var maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
        for polygon in polygons {
            for point in polygon.first ?? [] {
                minX = min(minX, point.x); maxX = max(maxX, point.x)
                minY = min(minY, point.y); maxY = max(maxY, point.y)
            }
        }
        bounds = minX <= maxX ? CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY) : .zero
    }

    /// Point-in-outline test: inside an outer ring and outside every hole of the same polygon.
    public func contains(_ point: CGPoint) -> Bool {
        guard bounds.contains(point) else { return false }
        for polygon in polygons {
            guard let outer = polygon.first, Self.ring(outer, contains: point) else { continue }
            if !polygon.dropFirst().contains(where: { Self.ring($0, contains: point) }) { return true }
        }
        return false
    }

    /// Even-odd ray casting.
    static func ring(_ ring: [CGPoint], contains point: CGPoint) -> Bool {
        var inside = false
        var previous = ring[ring.count - 1]
        for current in ring {
            if (current.y > point.y) != (previous.y > point.y),
               point.x < (previous.x - current.x) * (point.y - current.y) / (previous.y - current.y) + current.x {
                inside.toggle()
            }
            previous = current
        }
        return inside
    }
}

/// The Turkey overview map: the display polygons of all provinces in one plane, with hit testing.
/// Read from the packs' boundary sections only.
public struct TurkeyMapData: Sendable, Equatable {
    public let outlines: [ProvinceOutline]
    /// Union of every outline's bounds (`.zero` when empty).
    public let bounds: CGRect
    /// Provinces whose outline could not be read (damaged or missing pack); drawn nowhere.
    public let failedCodes: [String]

    static let referenceLatitude = 39.0
    static let referenceLongitude = 35.0

    public init(outlines: [ProvinceOutline], failedCodes: [String] = []) {
        self.outlines = outlines
        self.failedCodes = failedCodes
        let boxes = outlines.map(\.bounds).filter { !$0.isEmpty }
        bounds = boxes.dropFirst().reduce(boxes.first ?? .zero) { $0.union($1) }
    }

    /// Equirectangular projection around the centre of Turkey (x east, y south, degrees).
    public static func project(_ point: GeoPoint) -> CGPoint {
        let scale = cos(referenceLatitude * .pi / 180)
        return CGPoint(x: (point.longitude - referenceLongitude) * scale,
                       y: -(point.latitude - referenceLatitude))
    }

    /// The province under `point` (map plane coordinates), if any. Where outlines overlap by a few
    /// metres the lower plate code wins.
    public func provinceCode(at point: CGPoint) -> String? {
        outlines.first { $0.contains(point) }?.code
    }

    public func outline(code: String) -> ProvinceOutline? {
        outlines.first { $0.code == code }
    }

    /// Projects one pack boundary's display polygons.
    public static func outline(code: String, display: PackBoundary.Polygons) -> ProvinceOutline {
        ProvinceOutline(code: code, polygons: display.map { $0.map { $0.map(project) } })
    }

    /// Reads the display polygon of every entry (boundary sections only). Entries that fail are
    /// listed in `failedCodes`; the others are still drawn.
    public static func load(entries: [ProvinceManifestEntry], store: BundledProvincePackStore) -> TurkeyMapData {
        var outlines: [ProvinceOutline] = []
        var failed: [String] = []
        for entry in entries.sorted(by: { $0.plate < $1.plate }) {
            do {
                outlines.append(outline(code: entry.code, display: try store.loadBoundary(for: entry).display))
            } catch {
                failed.append(entry.code)
            }
        }
        return TurkeyMapData(outlines: outlines, failedCodes: failed)
    }
}

/// Maps between the map plane and a view of a given size (fit with padding, centred, y down).
public struct MapViewport: Equatable, Sendable {
    public let scale: CGFloat
    public let offset: CGPoint

    /// A viewport that fits `bounds` into `size` with `padding` on every side.
    public init(bounds: CGRect, size: CGSize, padding: CGFloat) {
        let availableWidth = max(size.width - 2 * padding, 1)
        let availableHeight = max(size.height - 2 * padding, 1)
        guard bounds.width > 0, bounds.height > 0 else {
            scale = 1
            offset = CGPoint(x: size.width / 2, y: size.height / 2)
            return
        }
        scale = min(availableWidth / bounds.width, availableHeight / bounds.height)
        offset = CGPoint(x: size.width / 2 - bounds.midX * scale, y: size.height / 2 - bounds.midY * scale)
    }

    public func viewPoint(fromMap point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + offset.x, y: point.y * scale + offset.y)
    }

    public func mapPoint(fromView point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - offset.x) / scale, y: (point.y - offset.y) / scale)
    }
}
