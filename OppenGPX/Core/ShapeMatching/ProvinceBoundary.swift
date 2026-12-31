import Foundation

/// Province outline (the "control polygon"): polygons made of rings, the first
/// ring of each polygon is the outer boundary and the rest are holes.
///
/// The matcher takes it from the pack's boundary section (`ShapeMatchProvince(graph:)`); tools and tests can
/// supply their own, for example from GeoJSON.
public final class ProvinceBoundary: @unchecked Sendable {
    /// polygons -> rings -> points
    public let polygons: [[[GeoPoint]]]
    public let bounds: GeoBounds

    private let lock = NSLock()
    private var masks: [SafeMaskKey: SafeMask] = [:]

    public init(polygons: [[[GeoPoint]]]) {
        self.polygons = polygons
        var minLat = Double.infinity, maxLat = -Double.infinity
        var minLon = Double.infinity, maxLon = -Double.infinity
        for polygon in polygons { for ring in polygon { for p in ring {
            minLat = min(minLat, p.latitude); maxLat = max(maxLat, p.latitude)
            minLon = min(minLon, p.longitude); maxLon = max(maxLon, p.longitude)
        } } }
        bounds = GeoBounds(minLatitude: minLat, minLongitude: minLon, maxLatitude: maxLat, maxLongitude: maxLon)
    }

    /// Reads Polygon / MultiPolygon geometry from a GeoJSON file (FeatureCollection,
    /// Feature or bare geometry; coordinates are `[lon, lat]`).
    public convenience init(geojsonURL: URL) throws {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: geojsonURL))
        var geometries: [[String: Any]] = []
        if let dict = object as? [String: Any] {
            if let features = dict["features"] as? [[String: Any]] {
                geometries = features.compactMap { $0["geometry"] as? [String: Any] }
            } else if let geometry = dict["geometry"] as? [String: Any] {
                geometries = [geometry]
            } else {
                geometries = [dict]
            }
        }
        func ring(_ value: Any) -> [GeoPoint] {
            (value as? [[Double]] ?? []).map { GeoPoint(latitude: $0[1], longitude: $0[0]) }
        }
        var result: [[[GeoPoint]]] = []
        for geometry in geometries {
            switch geometry["type"] as? String {
            case "Polygon":
                result.append((geometry["coordinates"] as? [Any] ?? []).map(ring))
            case "MultiPolygon":
                for polygon in geometry["coordinates"] as? [Any] ?? [] {
                    result.append((polygon as? [Any] ?? []).map(ring))
                }
            default:
                break
            }
        }
        guard !result.isEmpty else {
            throw NSError(domain: "ProvinceBoundary", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no polygon geometry in \(geojsonURL.lastPathComponent)"])
        }
        self.init(polygons: result)
    }

    /// Exact even-odd point-in-polygon test (slow; for tests and one-off checks).
    public func contains(_ p: GeoPoint) -> Bool {
        for polygon in polygons {
            var inside = false
            for ring in polygon where ring.count > 2 {
                var j = ring.count - 1
                for i in 0..<ring.count {
                    let a = ring[i], b = ring[j]
                    if (a.latitude > p.latitude) != (b.latitude > p.latitude),
                       p.longitude < (b.longitude - a.longitude) * (p.latitude - a.latitude) / (b.latitude - a.latitude) + a.longitude {
                        inside.toggle()
                    }
                    j = i
                }
            }
            if inside { return true }
        }
        return false
    }

    /// Raster of cells that are inside the province with at least about
    /// `marginMeters` to the boundary. Built once per parameter set and cached.
    func safeMask(cellMeters: Double, marginMeters: Double) -> SafeMask {
        let key = SafeMaskKey(cellMeters: cellMeters, marginMeters: marginMeters)
        lock.lock()
        defer { lock.unlock() }
        if let cached = masks[key] { return cached }
        let mask = SafeMask(boundary: self, cellMeters: cellMeters, marginMeters: marginMeters)
        masks[key] = mask
        return mask
    }
}

private struct SafeMaskKey: Hashable {
    let cellMeters: Double
    let marginMeters: Double
}

/// Inside-with-margin raster. Rows are filled by scanline (even-odd over all
/// rings), then eroded by `ceil(margin / cell)` cells (square structuring
/// element, so the margin is at least the requested distance along the axes).
final class SafeMask: @unchecked Sendable {
    let columns: Int
    let rows: Int
    let minLatitude: Double
    let minLongitude: Double
    let cellLatitude: Double
    let cellLongitude: Double
    private let cells: UnsafeMutablePointer<UInt8>

    init(boundary: ProvinceBoundary, cellMeters: Double, marginMeters: Double) {
        let bounds = boundary.bounds
        let centerLatitude = (bounds.minLatitude + bounds.maxLatitude) / 2
        cellLatitude = cellMeters / LocalPlane.metersPerDegreeLatitude
        cellLongitude = cellMeters / (LocalPlane.metersPerDegreeLatitude * cos(centerLatitude * .pi / 180))
        minLatitude = bounds.minLatitude
        minLongitude = bounds.minLongitude
        columns = max(1, Int(((bounds.maxLongitude - bounds.minLongitude) / cellLongitude).rounded(.up)) + 1)
        rows = max(1, Int(((bounds.maxLatitude - bounds.minLatitude) / cellLatitude).rounded(.up)) + 1)
        let count = columns * rows

        // Crossings of every ring edge with the row centre lines.
        var crossings = [[Double]](repeating: [], count: rows)
        for polygon in boundary.polygons {
            for ring in polygon where ring.count > 2 {
                var previous = ring[ring.count - 1]
                for current in ring {
                    defer { previous = current }
                    guard previous.latitude != current.latitude else { continue }
                    let low = min(previous.latitude, current.latitude), high = max(previous.latitude, current.latitude)
                    var firstRow = Int(((low - bounds.minLatitude) / cellLatitude - 0.5).rounded(.up))
                    var lastRow = Int(((high - bounds.minLatitude) / cellLatitude - 0.5).rounded(.down))
                    firstRow = max(firstRow, 0); lastRow = min(lastRow, rows - 1)
                    if firstRow > lastRow { continue }
                    for row in firstRow...lastRow {
                        let latitude = bounds.minLatitude + (Double(row) + 0.5) * cellLatitude
                        // Same half-open rule as the point-in-polygon test.
                        guard (previous.latitude > latitude) != (current.latitude > latitude) else { continue }
                        let t = (latitude - previous.latitude) / (current.latitude - previous.latitude)
                        crossings[row].append(previous.longitude + t * (current.longitude - previous.longitude))
                    }
                }
            }
        }
        let inside = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
        inside.initialize(repeating: 0, count: count)
        for row in 0..<rows {
            let xs = crossings[row].sorted()
            var index = 0
            while index + 1 < xs.count {
                let first = Int(((xs[index] - bounds.minLongitude) / cellLongitude - 0.5).rounded(.up))
                let last = Int(((xs[index + 1] - bounds.minLongitude) / cellLongitude - 0.5).rounded(.down))
                if first <= last {
                    for column in max(first, 0)...min(last, columns - 1) { inside[row * columns + column] = 1 }
                }
                index += 2
            }
        }

        // Erode by the margin.
        let radius = max(1, Int((marginMeters / cellMeters).rounded(.up)))
        let eroded = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
        eroded.initialize(repeating: 0, count: count)
        // Separable square erosion: horizontal run test, then vertical.
        let horizontal = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
        horizontal.initialize(repeating: 0, count: count)
        for row in 0..<rows {
            var run = 0
            for column in 0..<columns {
                if inside[row * columns + column] == 1 { run += 1 } else { run = 0 }
                // A cell survives if the 2r+1 window centred on it is all inside.
                if column >= 2 * radius && run >= 2 * radius + 1 { horizontal[row * columns + column - radius] = 1 }
            }
        }
        for column in 0..<columns {
            var run = 0
            for row in 0..<rows {
                if horizontal[row * columns + column] == 1 { run += 1 } else { run = 0 }
                if row >= 2 * radius && run >= 2 * radius + 1 { eroded[(row - radius) * columns + column] = 1 }
            }
        }
        inside.deallocate()
        horizontal.deallocate()
        cells = eroded
    }

    deinit { cells.deallocate() }

    @inline(__always)
    func isSafe(_ point: GeoPoint) -> Bool {
        let column = Int(((point.longitude - minLongitude) / cellLongitude).rounded(.down))
        let row = Int(((point.latitude - minLatitude) / cellLatitude).rounded(.down))
        guard column >= 0, column < columns, row >= 0, row < rows else { return false }
        return cells[row * columns + column] == 1
    }
}
