import SwiftUI

/// Caches the SwiftUI paths built from the projected road polylines of a cell (and the province outline), so a
/// redraw while panning or zooming only strokes ready-made paths. Used from the Canvas draw closure on the main
/// thread; the lock keeps it safe if SwiftUI ever renders elsewhere.
final class RoadPathCache: @unchecked Sendable {
    private let lock = NSLock()
    private struct Key: Hashable {
        let province: String
        let draw: RoadCellDraw
    }
    private var roads: [Key: Path] = [:]
    private var outline: (code: String, path: Path)?
    private static let limit = 6_000

    func path(for draw: RoadCellDraw, province: String, index: RoadMapIndex) -> Path {
        let key = Key(province: province, draw: draw)
        lock.lock()
        if let cached = roads[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let set = index.polylines(for: draw)
        var path = Path()
        for polyline in 0..<set.polylineCount {
            let start = Int(set.offsets[polyline]), end = Int(set.offsets[polyline + 1])
            guard end - start >= 2 else { continue }
            path.move(to: set.points[start])
            for point in set.points[(start + 1)..<end] { path.addLine(to: point) }
        }
        lock.lock()
        if roads.count >= Self.limit { roads.removeAll(keepingCapacity: true) }
        roads[key] = path
        lock.unlock()
        return path
    }

    func outlinePath(for scene: ProvinceMapScene) -> Path {
        lock.lock()
        defer { lock.unlock() }
        if let outline, outline.code == scene.provinceCode { return outline.path }
        var path = Path()
        for polygon in scene.boundary {
            for ring in polygon where ring.count >= 3 {
                path.addLines(ring)
                path.closeSubpath()
            }
        }
        outline = (scene.provinceCode, path)
        return path
    }
}
