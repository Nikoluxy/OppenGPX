import CoreGraphics
import Foundation

/// Raster tiles of the road network for the zoom range between the vector map and the province-wide rasters.
///
/// | metres per pixel | what the map draws |
/// |---|---|
/// | below 5 | vector strokes (`RoadMapIndex.plan`): every tier, the full 3 m display geometry, nothing thinned, filled or simplified |
/// | 5 up to 100 | **tiles of 256 x 256 points** of every feature of every tier (no thinning, no coverage fill), rendered in the background at the display's backing scale (256 px on a 1x display, 512 px on 2x); the vector map is the placeholder until a tile is ready |
/// | 100 and above | the pooled province rasters (`RoadFarRaster`) |
///
/// Tile levels: **5, 10, 20, 40 and 80 m/px** (a factor of two apart; a view uses the level nearest in the logarithm, so a tile is shown at 0.71x
/// to 1.41x of its size, never blurrier or thicker than that). 5 m/px is the first level on purpose: it is exactly the zoom the
/// vector map ends at, so the stroke widths there are the same (`MapRoadStyle.detailBoost`; only the path tier is a quarter wider in a tile, 1.25 pt against 1.0 pt, because a tile line is never thinner than one point) and the switch at 5 m/px shows no jump. A tile covers
/// 1.28 / 2.56 / 5.12 / 10.24 / 20.48 km; tiles are cells of a grid in the map plane with its origin at the plane origin (the province centre), so the
/// levels nest. Every tile is an **8-bit alpha mask** (64 KiB at 1x, 256 KiB at 2x, tinted with the road ink colour when drawn): each tier is
/// stroked with the opacity and width (in points) the vector map uses (`MapRoadStyle`).
public struct RoadTileKey: Hashable, Sendable {
    /// Index into `RoadTiles.levels`.
    public let level: Int
    public let column: Int32
    public let row: Int32
    /// Pixels per point of the tile image (1 on a 1x display, 2 on a Retina display): the image is `tileSize * scale` pixels square.
    public let scale: Int

    public init(level: Int, column: Int32, row: Int32, scale: Int = 1) {
        self.level = level
        self.column = column
        self.row = row
        self.scale = scale
    }

    /// The same tile at another resolution.
    public func at(scale newScale: Int) -> RoadTileKey { RoadTileKey(level: level, column: column, row: row, scale: newScale) }
}

/// What a camera needs: the tile level, the resolution the tiles are rendered at, and the tiles (nearest to the view's middle first).
public struct RoadTilePlan: Sendable {
    public let level: Int
    public let scale: Int
    /// Empty when the view needs more tiles than the budget guarantees (a huge window): the map then draws the vector map.
    public let keys: [RoadTileKey]
}

public enum RoadTiles {
    /// Side of a tile in points (the tile image has `tileSize * scale` pixels).
    public static let tileSize = 256
    public static let levels: [Double] = [5, 10, 20, 40, 80]
    public static let minimumMetersPerPixel = 5.0
    /// From here the province rasters take over (`RoadFarRaster.minimumMetersPerPixel`).
    public static var maximumMetersPerPixel: Double { RoadFarRaster.minimumMetersPerPixel }
    /// The highest resolution tiles are rendered at (pixels per point).
    public static let maximumScale = 3
    /// The tiles of the current view must fit the byte budget with this much room to spare (the budget also holds the neighbouring tiles
    /// of a pan, the previous zoom's tiles and the other scene's tiles), see `maximumTilesPerView`.
    public static let viewHeadroom = 1.5

    /// The tile resolution for a display's backing scale: the next whole number (1.0 -> 1, 2.0 -> 2, 1.5 -> 2), at most `maximumScale`.
    public static func scale(forDisplayScale displayScale: Double) -> Int {
        guard displayScale.isFinite, displayScale > 1.000_001 else { return 1 }
        return min(Int(ceil(displayScale - 1e-6)), maximumScale)
    }

    /// Bytes of one tile image (8 bits per pixel).
    public static func tileBytes(scale: Int) -> Int { tileSize * scale * tileSize * scale }

    /// The most tiles one view may need at `scale`: the budget divided by `viewHeadroom` and the tile size. 64 MiB: 682 at 1x, 170 at 2x, 75 at 3x.
    public static func maximumTilesPerView(scale: Int, limitBytes: Int = RoadTileBudget.defaultLimitBytes) -> Int {
        Int(Double(limitBytes) / viewHeadroom) / tileBytes(scale: scale)
    }

    /// The tile level used at `metersPerPixel`; nil outside 5 ..< 100 m/px.
    public static func levelIndex(forMetersPerPixel mpp: Double) -> Int? {
        guard mpp >= minimumMetersPerPixel, mpp < maximumMetersPerPixel else { return nil }
        return levels.indices.min { abs(log(mpp / levels[$0])) < abs(log(mpp / levels[$1])) }
    }

    /// Side of a tile in map-plane metres.
    public static func tileMeters(level: Int) -> Double { Double(tileSize) * levels[level] }

    /// The map-plane rectangle a tile covers.
    public static func rect(of key: RoadTileKey) -> CGRect {
        let side = tileMeters(level: key.level)
        return CGRect(x: Double(key.column) * side, y: Double(key.row) * side, width: side, height: side)
    }

    /// The tiles that cover `visible` at `level`, nearest to the middle of the view first (the order they are rendered in). Empty when the view needs
    /// more than `maximumTilesPerView(scale:)` tiles.
    public static func keys(visible: CGRect, level: Int, scale: Int = 1, limitBytes: Int = RoadTileBudget.defaultLimitBytes) -> [RoadTileKey] {
        let side = tileMeters(level: level)
        let c0 = floor(Double(visible.minX) / side), c1 = floor(Double(visible.maxX) / side)
        let r0 = floor(Double(visible.minY) / side), r1 = floor(Double(visible.maxY) / side)
        guard c0.isFinite, c1.isFinite, r0.isFinite, r1.isFinite, c1 >= c0, r1 >= r0,
              (c1 - c0 + 1) * (r1 - r0 + 1) <= Double(maximumTilesPerView(scale: scale, limitBytes: limitBytes)) else { return [] }
        var keys: [(key: RoadTileKey, distance: Double)] = []
        let middle = CGPoint(x: visible.midX, y: visible.midY)
        for row in Int32(r0)...Int32(r1) { for column in Int32(c0)...Int32(c1) {
            let key = RoadTileKey(level: level, column: column, row: row, scale: scale)
            let rect = rect(of: key)
            keys.append((key, Double(hypot(rect.midX - middle.x, rect.midY - middle.y))))
        } }
        return keys.sorted { $0.distance < $1.distance }.map(\.key)
    }

    /// What the camera needs at `metersPerPixel`: the level and the tiles, at the display's resolution, or at a lower one when the window is so
    /// large that its tiles would not fit the budget at the display's resolution (a 2x display with a huge window then gets 1x tiles; beyond
    /// the 1x limit `keys` is empty and the map shows the vector map). nil outside 5 ..< 100 m/px.
    public static func plan(visible: CGRect, metersPerPixel mpp: Double, displayScale: Double,
                            limitBytes: Int = RoadTileBudget.defaultLimitBytes) -> RoadTilePlan? {
        guard let level = levelIndex(forMetersPerPixel: mpp) else { return nil }
        for scale in stride(from: scale(forDisplayScale: displayScale), through: 1, by: -1) {
            let keys = keys(visible: visible, level: level, scale: scale, limitBytes: limitBytes)
            if !keys.isEmpty { return RoadTilePlan(level: level, scale: scale, keys: keys) }
        }
        return RoadTilePlan(level: level, scale: 1, keys: [])
    }
}

/// One rendered tile: an 8-bit alpha mask (`tileSize * scale` px square, row 0 = the northern edge) and the plane rectangle it covers.
public final class RoadTile: @unchecked Sendable {
    public let key: RoadTileKey
    public let image: CGImage
    public let rect: CGRect
    /// Features stroked into the tile (a feature on a tile border counts in both tiles).
    public let edgeCount: Int
    public let renderSeconds: Double

    init(key: RoadTileKey, image: CGImage, edgeCount: Int, renderSeconds: Double) {
        self.key = key
        self.image = image
        self.rect = RoadTiles.rect(of: key)
        self.edgeCount = edgeCount
        self.renderSeconds = renderSeconds
    }

    public var byteCount: Int { image.bytesPerRow * image.height }
    /// Map-plane metres per image pixel.
    public var pixelMeters: Double { RoadTiles.levels[key.level] / Double(key.scale) }
}

/// Renders tiles. Pure CPU work: call it off the main thread (`renderAsync`, or the scheduler).
public enum RoadTileRenderer {
    /// Edges between two cancellation checks (and two `checkpoint` calls).
    public static let checkInterval = 512

    /// Strokes every feature of every tier that touches the tile (path first, major last, so the better road is on top) into an alpha-only
    /// context of `tileSize * key.scale` pixels (stroke widths are in points, so they are `scale` times as many pixels). nil when cancelled (checked
    /// every `checkInterval` features and after each tier: nothing is returned or installed) or when the context cannot be made. `checkpoint` is called with
    /// the number of features stroked so far at every check (a test seam: tests cancel the running task from it to prove that a render stopped midway
    /// installs nothing).
    public static func render(key: RoadTileKey, index: RoadMapIndex, checkpoint: ((Int) -> Void)? = nil) -> RoadTile? {
        let started = DispatchTime.now().uptimeNanoseconds
        let scale = CGFloat(max(key.scale, 1))
        let size = RoadTiles.tileSize * max(key.scale, 1)
        let level = RoadTiles.levels[key.level]
        let rect = RoadTiles.rect(of: key)
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size, space: nil,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.alphaOnly.rawValue)) else { return nil }
        context.setLineCap(.butt)
        context.setLineJoin(.bevel)
        context.setAllowsAntialiasing(true)
        // Roads a little outside the tile still reach into it with their width.
        let query = rect.insetBy(dx: -3 * level, dy: -3 * level)
        // Simplification at half a (device) pixel, as in the vector map.
        let tolerance = RoadMapIndex.simplificationTolerance(metersPerPixel: CGFloat(level) / scale)
        let pixelsPerMeter = scale / CGFloat(level)
        // The strokes are as wide as the vector map's at the level's own zoom (the 5 m/px level continues the vector map's widened strokes).
        let boost = CGFloat(MapRoadStyle.detailBoost(metersPerPixel: CGFloat(level)))
        var points: [CGPoint] = [], scratch: [GeoPoint] = []
        var processed = 0, stroked = 0
        for tier in [RoadTier.path, .minor, .secondary, .major] {
            context.setStrokeColor(CGColor(gray: 0, alpha: MapRoadStyle.opacity(of: tier)))   // alpha-only context: the opacity is all that is kept
            context.setLineWidth(MapRoadStyle.fillLineWidth(of: tier) * boost * scale)
            var inPath = 0
            for id in index.edgeIDs(touching: query, tier: tier) {
                processed += 1
                if processed % checkInterval == 0 {
                    checkpoint?(processed)
                    if Task.isCancelled { return nil }
                }
                points.removeAll(keepingCapacity: true)
                guard index.appendProjected(feature: Int(id), tolerance: tolerance, to: &points, scratch: &scratch) >= 2 else { continue }
                var minX = points[0].x, maxX = minX, minY = points[0].y, maxY = minY
                for point in points { minX = min(minX, point.x); maxX = max(maxX, point.x); minY = min(minY, point.y); maxY = max(maxY, point.y) }
                guard maxX >= query.minX, minX <= query.maxX, maxY >= query.minY, minY <= query.maxY else { continue }
                // Map plane (y south) -> bitmap (CoreGraphics y runs up, row 0 is the northern edge).
                context.move(to: CGPoint(x: (points[0].x - rect.minX) * pixelsPerMeter, y: CGFloat(size) - (points[0].y - rect.minY) * pixelsPerMeter))
                for point in points.dropFirst() {
                    context.addLine(to: CGPoint(x: (point.x - rect.minX) * pixelsPerMeter, y: CGFloat(size) - (point.y - rect.minY) * pixelsPerMeter))
                }
                stroked += 1
                inPath += 1
                if inPath == 4_096 { context.strokePath(); inPath = 0 }   // one path per 4,096 features: a path per edge or per province are both far slower
            }
            context.strokePath()
            if Task.isCancelled { return nil }
        }
        guard let image = context.makeImage() else { return nil }
        return RoadTile(key: key, image: image, edgeCount: stroked, renderSeconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9)
    }

    @concurrent
    public static func renderAsync(key: RoadTileKey, index: RoadMapIndex) async -> RoadTile? {
        render(key: key, index: index)
    }
}

/// The byte budget shared by the tile caches of all province scenes (default 64 MiB). Every `RoadTileCache` is a view of one budget; when an
/// insertion takes the total over the limit, tiles are evicted in this order until it fits again:
/// 1. tiles of **non-current scenes** (every scene but the one the scheduler is aiming at), least recently used first;
/// 2. tiles of the current scene that are **not in the current view** (the previous zoom's tiles, other resolutions, tiles that a pan left behind), least recently used first.
/// The tiles of the current view (`RoadTileCache.markCurrent(keys:)`) are never evicted. They always fit: `RoadTiles.plan` asks for at most
/// `RoadTiles.maximumTilesPerView` tiles, which is the budget divided by 1.5 and the tile size.
public final class RoadTileBudget: @unchecked Sendable {
    public static let defaultLimitBytes = 64 * 1_024 * 1_024

    public let limitBytes: Int
    private struct EntryKey: Hashable { let owner: UInt64; let key: RoadTileKey }
    private let lock = NSLock()
    private var entries: [EntryKey: (tile: RoadTile, stamp: UInt64)] = [:]
    private var clock: UInt64 = 0
    private var bytes = 0
    private var nextOwner: UInt64 = 0
    private var current: (owner: UInt64, keys: Set<RoadTileKey>)?

    public init(limitBytes: Int = RoadTileBudget.defaultLimitBytes) {
        self.limitBytes = limitBytes
    }

    /// A new cache (one per province scene) that counts against this budget.
    public func makeCache() -> RoadTileCache {
        lock.lock()
        nextOwner += 1
        let owner = nextOwner
        lock.unlock()
        return RoadTileCache(budget: self, owner: owner)
    }

    /// Tiles and bytes held by all caches.
    public var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
    public var byteCount: Int { lock.lock(); defer { lock.unlock() }; return bytes }

    func tile(owner: UInt64, key: RoadTileKey) -> RoadTile? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[EntryKey(owner: owner, key: key)] else { return nil }
        clock += 1
        entry.stamp = clock
        entries[EntryKey(owner: owner, key: key)] = entry
        return entry.tile
    }

    func contains(owner: UInt64, key: RoadTileKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[EntryKey(owner: owner, key: key)] != nil
    }

    func insert(owner: UInt64, tile: RoadTile) {
        lock.lock()
        defer { lock.unlock() }
        let entryKey = EntryKey(owner: owner, key: tile.key)
        if let old = entries[entryKey] { bytes -= old.tile.byteCount }
        clock += 1
        entries[entryKey] = (tile, clock)
        bytes += tile.byteCount
        evictLocked()
    }

    func markCurrent(owner: UInt64, keys: [RoadTileKey]) {
        lock.lock()
        defer { lock.unlock() }
        current = (owner, Set(keys))
        evictLocked()
    }

    func resignCurrent(owner: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if current?.owner == owner { current = nil }
    }

    func remove(owner: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        for (key, entry) in entries where key.owner == owner {
            bytes -= entry.tile.byteCount
            entries[key] = nil
        }
        if current?.owner == owner { current = nil }
    }

    func statistics(owner: UInt64) -> (count: Int, bytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        var count = 0, total = 0
        for (key, entry) in entries where key.owner == owner { count += 1; total += entry.tile.byteCount }
        return (count, total)
    }

    func anyScale(owner: UInt64, of key: RoadTileKey) -> RoadTile? {
        lock.lock()
        defer { lock.unlock() }
        for scale in stride(from: RoadTiles.maximumScale, through: 1, by: -1) {
            if let entry = entries[EntryKey(owner: owner, key: key.at(scale: scale))] { return entry.tile }
        }
        return nil
    }

    /// Evicts until the total fits (see the type's documentation for the order); lock held.
    private func evictLocked() {
        while bytes > limitBytes {
            var victim: (key: EntryKey, rank: Int, stamp: UInt64)?
            for (key, entry) in entries {
                let isCurrentScene = current?.owner == key.owner
                if isCurrentScene, current?.keys.contains(key.key) == true { continue }   // the current view is never evicted
                let rank = isCurrentScene ? 1 : 0
                if let best = victim, (best.rank, best.stamp) <= (rank, entry.stamp) { continue }
                victim = (key, rank, entry.stamp)
            }
            guard let victim else { return }   // only protected tiles are left (cannot happen within `maximumTilesPerView`)
            bytes -= entries[victim.key]?.tile.byteCount ?? 0
            entries[victim.key] = nil
        }
    }
}

/// The rendered tiles of one province scene. It counts against a `RoadTileBudget` that all scenes share (`ProvinceMapScene` makes its cache
/// from the store's budget); `init(limitBytes:)` makes a cache with a budget of its own. Drawing and the scheduler's lookups count as use.
public final class RoadTileCache: @unchecked Sendable {
    public let budget: RoadTileBudget
    private let owner: UInt64

    init(budget: RoadTileBudget, owner: UInt64) {
        self.budget = budget
        self.owner = owner
    }

    /// A cache with a budget of its own.
    public convenience init(limitBytes: Int = RoadTileBudget.defaultLimitBytes) {
        let budget = RoadTileBudget(limitBytes: limitBytes)
        self.init(budget: budget, owner: 0)
    }

    deinit { budget.remove(owner: owner) }

    /// The byte limit of the budget this cache counts against.
    public var limitBytes: Int { budget.limitBytes }

    public func tile(for key: RoadTileKey) -> RoadTile? { budget.tile(owner: owner, key: key) }

    /// A tile of the same place at any resolution (the sharpest cached one), for the moment after the display's scale changed and before the
    /// new tiles are rendered.
    public func tileAtAnyScale(_ key: RoadTileKey) -> RoadTile? { budget.anyScale(owner: owner, of: key) }

    /// Whether a tile is cached (not counted as a use).
    public func contains(_ key: RoadTileKey) -> Bool { budget.contains(owner: owner, key: key) }

    public func insert(_ tile: RoadTile) { budget.insert(owner: owner, tile: tile) }

    /// Declares this cache's scene the current one and `keys` the tiles of its current view: those are never evicted, and the tiles of the
    /// other scenes go first when the budget is exceeded.
    public func markCurrent(keys: [RoadTileKey]) { budget.markCurrent(owner: owner, keys: keys) }

    /// This scene is no longer the one on screen (its tiles become evictable).
    public func resignCurrent() { budget.resignCurrent(owner: owner) }

    public func removeAll() { budget.remove(owner: owner) }

    public var count: Int { budget.statistics(owner: owner).count }
    public var byteCount: Int { budget.statistics(owner: owner).bytes }
}

/// Decides which tiles to render for the camera, renders them in the background (at most `maxConcurrent` at a time, the ones nearest to the
/// view's middle first), and cancels the render of a tile that has left the view and every render when the province changes. Used by
/// `ResultsBrowserModel`; the benchmark and the tests drive it directly.
@MainActor
public final class RoadTileScheduler {
    public typealias Renderer = @Sendable (RoadTileKey, RoadMapIndex) async -> RoadTile?

    public let maxConcurrent: Int
    /// Called on the main actor after a tile has been installed in the scene's cache.
    public var onTileReady: (@MainActor () -> Void)?
    public private(set) var completedCount = 0
    public private(set) var cancelledCount = 0
    public private(set) var failedCount = 0

    private let renderer: Renderer
    private var scene: ProvinceMapScene?
    private var pending: [RoadTileKey] = []
    private var running: [RoadTileKey: (task: Task<Void, Never>, token: UInt64)] = [:]
    private var nextToken: UInt64 = 0

    public init(maxConcurrent: Int = max(1, ProcessInfo.processInfo.activeProcessorCount - 2), renderer: Renderer? = nil) {
        self.maxConcurrent = maxConcurrent
        self.renderer = renderer ?? { key, index in await RoadTileRenderer.renderAsync(key: key, index: index) }
    }

    public var isIdle: Bool { running.isEmpty && pending.isEmpty }
    public var runningCount: Int { running.count }

    /// Aims the renderer at the tiles `camera` shows in a view of `viewSize` on a display of `displayScale` (nothing outside 5 ..< 100 m/px, or
    /// without a scene; a scene of nil also means the results screen is not on screen). Tiles are rendered at the display's resolution; when the
    /// scale changes (the window moved to another display) the renders of the old resolution are cancelled and the view is rendered again.
    public func update(scene newScene: ProvinceMapScene?, camera: MapCamera, viewSize: CGSize, displayScale: Double = 1) {
        if newScene !== scene {
            cancelAll()
            scene?.tiles.resignCurrent()
            scene = newScene
        }
        guard let scene, viewSize.width > 0, viewSize.height > 0,
              let plan = RoadTiles.plan(visible: camera.visibleBounds(in: viewSize), metersPerPixel: Double(camera.metersPerPixel), displayScale: displayScale) else {
            cancelAll()
            scene?.tiles.markCurrent(keys: [])
            return
        }
        let wanted = plan.keys
        let keep = Set(wanted)
        scene.tiles.markCurrent(keys: wanted)
        for (key, entry) in running where !keep.contains(key) {
            entry.task.cancel()
            running[key] = nil
            cancelledCount += 1
        }
        pending = wanted.filter { running[$0] == nil && !scene.tiles.contains($0) }
        pump()
    }

    /// Cancels every render in flight and forgets the queue (the province changed, or the view left the tile zoom range).
    public func cancelAll() {
        for (_, entry) in running {
            entry.task.cancel()
            cancelledCount += 1
        }
        running.removeAll()
        pending.removeAll()
    }

    /// Waits until nothing is queued or rendering (tests and the benchmark).
    public func waitUntilIdle() async {
        while !isIdle { try? await Task.sleep(for: .milliseconds(2)) }
    }

    private func pump() {
        guard let scene else { return }
        while running.count < maxConcurrent, !pending.isEmpty {
            let key = pending.removeFirst()
            guard running[key] == nil, !scene.tiles.contains(key) else { continue }
            nextToken += 1
            let token = nextToken, index = scene.index, cache = scene.tiles, renderer = renderer
            let task = Task { [weak self] in
                let tile = await renderer(key, index)
                self?.finished(key: key, token: token, tile: tile, cache: cache)
            }
            running[key] = (task, token)
        }
    }

    private func finished(key: RoadTileKey, token: UInt64, tile: RoadTile?, cache: RoadTileCache) {
        // A render that was cancelled (or superseded by a province change) is no longer in `running`: its result is dropped.
        guard running[key]?.token == token else { return }
        running[key] = nil
        if let tile {
            cache.insert(tile)
            completedCount += 1
            onTileReady?()
        } else {
            failedCount += 1
        }
        pump()
    }
}
