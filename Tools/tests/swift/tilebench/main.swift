import CoreGraphics
import Darwin
import Foundation

// Raster tile and province-raster measurements. Nothing here is a test: it prints what it measured.
//
//   swiftc -O -swift-version 6 OppenGPX/Core/Routing/*.swift OppenGPX/Core/Geometry/*.swift OppenGPX/Core/ShapeMatching/*.swift \
//       OppenGPX/State/*.swift Tools/tests/swift/tilebench/main.swift -o /tmp/ogpx-tilebench
//   /tmp/ogpx-tilebench OppenGPX/Resources/Routing
//
// 1. Tile render time (one tile at a time, cold, nothing else running) in Istanbul at 1x and 2x: the 20 densest tiles of each level and every tile
//    that holds a road: median / p95 / max.
// 2. Time until a full view is tiled after a camera change (the scheduler as the app runs it, cold cache), at 1x and 2x: zoom in on a dense core,
//    pan, zoom out through the levels, zoom back (cached). Measured from the update call until the scheduler is idle (it polls every 2 ms).
// 3. Province rasters at 1x and 2x (Istanbul, Ankara, Konya): render time, image bytes and the process's physical footprint; the tile budget.

let arguments = Array(CommandLine.arguments.dropFirst())
guard let routingPath = arguments.first else {
    print("usage: ogpx-tilebench <routing-dir>")
    exit(2)
}
let cache = ProvinceCache(directory: URL(fileURLWithPath: routingPath))
let viewSize = CGSize(width: 773, height: 418)

func footprintBytes() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

func megabytes(_ bytes: Int) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }

func statistics(_ values: [Double]) -> String {
    guard !values.isEmpty else { return "no samples" }
    let sorted = values.sorted()
    return String(format: "n=%d median %.1f ms, p95 %.1f ms, max %.1f ms", sorted.count, sorted[sorted.count / 2] * 1000, sorted[Int(Double(sorted.count - 1) * 0.95)] * 1000, sorted.last! * 1000)
}

func tileKey(containing point: CGPoint, level: Int, scale: Int = 1) -> RoadTileKey {
    let side = RoadTiles.tileMeters(level: level)
    return RoadTileKey(level: level, column: Int32(floor(Double(point.x) / side)), row: Int32(floor(Double(point.y) / side)), scale: scale)
}

print("machine: \(ProcessInfo.processInfo.activeProcessorCount) cores, \(ProcessInfo.processInfo.operatingSystemVersionString)")
print("tile levels \(RoadTiles.levels) m/px, tile \(RoadTiles.tileSize) pt (256 px at 1x, 512 px at 2x), shared tile budget \(megabytes(RoadTileBudget.defaultLimitBytes)); raster levels \(RoadFarRaster.levels) m/px from \(Int(RoadFarRaster.minimumMetersPerPixel)) m/px")

// MARK: 1. Tile render time, Istanbul

let istanbul = try await cache.province(for: "TR-34")
let scene = ProvinceMapScene(province: istanbul)
print("\n== 1. tile render time, TR-34 İstanbul (\(istanbul.graph.edgeCount) edges), one tile at a time ==")
let cells = scene.index.fineCellCounts()
for scale in [1, 2] {
    for level in RoadTiles.levels.indices {
        var perTile: [RoadTileKey: Int] = [:]
        for cell in cells { perTile[tileKey(containing: CGPoint(x: cell.rect.midX, y: cell.rect.midY), level: level, scale: scale), default: 0] += cell.perTier.reduce(0, +) }
        let ranked = perTile.sorted { $0.value > $1.value }
        var dense: [Double] = [], denseEdges: [Int] = []
        for (key, _) in ranked.prefix(20) {
            guard let tile = RoadTileRenderer.render(key: key, index: scene.index) else { continue }
            dense.append(tile.renderSeconds); denseEdges.append(tile.edgeCount)
        }
        print(String(format: "%dx level %2.0f m/px, 20 densest tiles (%d to %d edges stroked): %@", scale, RoadTiles.levels[level], denseEdges.min() ?? 0, denseEdges.max() ?? 0, statistics(dense)))
        var all: [Double] = []
        for (key, _) in ranked.prefix(3_000) {
            if let tile = RoadTileRenderer.render(key: key, index: scene.index) { all.append(tile.renderSeconds) }
        }
        print(String(format: "%dx level %2.0f m/px, every tile with roads (%d tiles): %@", scale, RoadTiles.levels[level], ranked.count, statistics(all)))
    }
}

// MARK: 2. Time until a view is tiled

print("\n== 2. time until the whole view is tiled after a camera change (scheduler, cold cache, 773x418 view, İstanbul) ==")
let maxConcurrentDefault = max(1, ProcessInfo.processInfo.activeProcessorCount - 2)
for (displayScale, maxConcurrent) in [(1.0, maxConcurrentDefault), (2.0, maxConcurrentDefault), (2.0, 1)] {
    print("display scale \(Int(displayScale))x, scheduler maxConcurrent \(maxConcurrent):")
    for core in DenseCoreViews.istanbulAnkara.filter({ $0.provinceCode == "TR-34" }).prefix(3) {
        let freshScene = ProvinceMapScene(province: istanbul)
        let scheduler = RoadTileScheduler(maxConcurrent: maxConcurrent)
        let center = freshScene.plane.point(GeoPoint(latitude: core.latitude, longitude: core.longitude))
        var steps: [(String, MapCamera)] = [("zoom to 12 m/px", MapCamera(center: center, scale: 1 / 12)), ("zoom out to 19 m/px", MapCamera(center: center, scale: 1 / 19)),
                                            ("zoom to 25 m/px", MapCamera(center: center, scale: 1 / 25))]
        var panned = MapCamera(center: center, scale: 1 / 25)
        for step in 1...3 {
            panned.pan(byView: CGSize(width: -viewSize.width * 0.4, height: 0))
            steps.append(("pan 40% of the view (\(step))", panned))
        }
        steps += [("zoom out to 50 m/px", MapCamera(center: center, scale: 1 / 50)), ("zoom out to 75 m/px", MapCamera(center: center, scale: 1 / 75)),
                  ("zoom in to 25 m/px (cached)", MapCamera(center: center, scale: 1 / 25))]
        var line = "  \(core.name):"
        for (label, camera) in steps {
            let wanted = RoadTiles.plan(visible: camera.visibleBounds(in: viewSize), metersPerPixel: Double(camera.metersPerPixel), displayScale: displayScale)?.keys.count ?? 0
            let before = freshScene.tiles.count
            let start = DispatchTime.now().uptimeNanoseconds
            scheduler.update(scene: freshScene, camera: camera, viewSize: viewSize, displayScale: displayScale)
            await scheduler.waitUntilIdle()
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            let layer = MapRoadLayer.make(scene: freshScene, camera: camera, size: viewSize, displayScale: displayScale)
            precondition(layer.pendingTileRects.isEmpty && layer.tiles.count == wanted, "view not fully tiled")
            line += String(format: "\n    %-30@ %3d tiles in view, %3d rendered: %7.0f ms", label as NSString, wanted, freshScene.tiles.count - before, ms)
        }
        print(line)
    }
}

// MARK: 3. Memory

print("\n== 3. province rasters and memory ==")
for (code, name) in [("TR-34", "İstanbul"), ("TR-06", "Ankara"), ("TR-42", "Konya")] {
    let province = try await cache.province(for: code)
    for rasterScale in [1, 2] {
        let provinceScene = ProvinceMapScene(province: province)
        let footprintBefore = footprintBytes()
        let start = DispatchTime.now().uptimeNanoseconds
        let rasters = await RoadFarRaster.renderLevels(index: provinceScene.index, bounds: provinceScene.bounds, scale: rasterScale)
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        provinceScene.setFarRasters(rasters, scale: rasterScale)
        let footprintAfter = footprintBytes()
        let bytes = rasters.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height }
        let pixels = rasters.reduce(0) { $0 + $1.image.width * $1.image.height }
        let levels = rasters.map { "\(Int($0.metersPerPixel)) m: \($0.image.width)x\($0.image.height)" }.joined(separator: ", ")
        print(String(format: "%@ %@ at %dx: far rasters (A8) %@ in %.2f s; image bytes %@ (%d px); footprint +%@; levels %@",
                     code, name, rasterScale, "\(rasters.count) levels", seconds, megabytes(bytes), pixels, megabytes(max(0, footprintAfter - footprintBefore)), levels))
        // The tile budget filled by a dense view.
        if code == "TR-34" {
            let scheduler = RoadTileScheduler()
            let core = DenseCoreViews.istanbulAnkara[0]
            let center = provinceScene.plane.point(GeoPoint(latitude: core.latitude, longitude: core.longitude))
            let beforeTiles = footprintBytes()
            for mpp in [12.0, 25, 50, 75] {
                scheduler.update(scene: provinceScene, camera: MapCamera(center: center, scale: CGFloat(1 / mpp)), viewSize: viewSize, displayScale: Double(rasterScale))
                await scheduler.waitUntilIdle()
            }
            print(String(format: "  tile cache at %dx after viewing %@ at 12, 25, 50 and 75 m/px: %d tiles, %@ (budget %@); footprint +%@", rasterScale, core.name, provinceScene.tiles.count,
                         megabytes(provinceScene.tiles.byteCount), megabytes(RoadTileBudget.defaultLimitBytes), megabytes(max(0, footprintBytes() - beforeTiles))))
        }
    }
}
