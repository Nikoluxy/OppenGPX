import CoreGraphics
import Foundation
import Observation

/// Everything the schematic map needs for one province: projection, outline and the road index.
public final class ProvinceMapScene: @unchecked Sendable {
    public let provinceCode: String
    public let plane: MapPlane
    public let index: RoadMapIndex
    /// The province pack (the route overlay reads the display geometry of the route's edges from it).
    public var graph: RoutingGraph { index.graph }
    /// Display polygon(s): polygons -> rings -> points in map-plane metres (empty without a boundary section).
    public let boundary: [[[CGPoint]]]
    /// Bounds of the province (outline, or the graph's bounds without an outline).
    public let bounds: CGRect
    /// How long building the index took, for the measurements.
    public let buildSeconds: Double

    /// The raster tiles rendered for this province (5 up to 100 m/px); they count against the byte budget all scenes of a `MapSceneStore` share.
    public let tiles: RoadTileCache

    private let rasterLock = NSLock()
    private var farRasters: [RoadFarRaster] = []
    private var farRasterScale = 1

    /// Installs the far-zoom rasters once they are rendered (a background task does that after the scene is shown), rendered at `scale` pixels per point.
    public func setFarRasters(_ rasters: [RoadFarRaster], scale: Int = 1) {
        rasterLock.lock()
        farRasters = rasters
        farRasterScale = scale
        rasterLock.unlock()
    }

    /// Pixels per point of the installed rasters (1 when there are none).
    public var farRasterPixelScale: Int {
        rasterLock.lock()
        defer { rasterLock.unlock() }
        return farRasterScale
    }

    /// The installed rasters, finest first (tests and tools).
    public var debugFarRasters: [RoadFarRaster] {
        rasterLock.lock()
        defer { rasterLock.unlock() }
        return farRasters
    }

    /// True once the rasters are installed (a cached scene does not render them again).
    public var hasFarRasters: Bool {
        rasterLock.lock()
        defer { rasterLock.unlock() }
        return !farRasters.isEmpty
    }

    /// The raster to draw at `metersPerPixel` (100 m/px and coarser): the coarsest level not coarser than the view; when only coarser
    /// levels exist (a province wider than 307 km has no 100 m level) the finest one is used if it is at most 1.7x coarser than the
    /// view. nil when tiles or the vector map are used (below 100 m/px, or the rasters are not rendered yet).
    public func farRaster(forMetersPerPixel mpp: Double) -> RoadFarRaster? {
        guard mpp >= RoadFarRaster.minimumMetersPerPixel else { return nil }
        rasterLock.lock()
        defer { rasterLock.unlock() }
        if let level = farRasters.last(where: { $0.metersPerPixel <= mpp }) { return level }
        if let finest = farRasters.first, finest.metersPerPixel <= mpp * 1.7 { return finest }
        return nil
    }

    /// Builds the scene (index pass over all edges, about 45 ms for Istanbul): call off the main thread.
    public init(province: LoadedProvince, tileBudget: RoadTileBudget = RoadTileBudget()) {
        tiles = tileBudget.makeCache()
        let clock = DispatchTime.now().uptimeNanoseconds
        provinceCode = province.entry.code
        let graphBounds = province.graph.bounds
        plane = MapPlane(origin: graphBounds.center)
        let plane = plane
        let display = (try? province.graph.readBoundary())?.display ?? []
        boundary = display.map { $0.map { $0.map(plane.point) } }
        let outlinePoints = boundary.flatMap { $0.first ?? [] }
        if outlinePoints.isEmpty {
            bounds = MapPlane.bounds(of: [GeoPoint(latitude: graphBounds.minLatitude, longitude: graphBounds.minLongitude),
                                          GeoPoint(latitude: graphBounds.maxLatitude, longitude: graphBounds.maxLongitude)].map(plane.point))
        } else {
            bounds = MapPlane.bounds(of: outlinePoints)
        }
        index = RoadMapIndex(graph: province.graph, plane: plane)
        buildSeconds = Double(DispatchTime.now().uptimeNanoseconds - clock) / 1e9
    }
}

/// Keeps the scenes of the last two provinces (building one takes about 45 ms for Istanbul, plus the far-zoom raster). Their raster tiles share
/// one byte budget (64 MiB), not 32 MiB each.
public actor MapSceneStore {
    private var scenes: [ProvinceMapScene] = []
    private let capacity = 2
    private let budget: RoadTileBudget

    public init(tileBudget: RoadTileBudget = RoadTileBudget()) {
        budget = tileBudget
    }

    public func scene(for province: LoadedProvince) -> ProvinceMapScene {
        if let index = scenes.firstIndex(where: { $0.provinceCode == province.entry.code }) {
            let hit = scenes.remove(at: index)
            scenes.append(hit)
            return hit
        }
        let built = ProvinceMapScene(province: province, tileBudget: budget)
        scenes.append(built)
        if scenes.count > capacity { scenes.removeFirst(scenes.count - capacity) }
        return built
    }
}

/// The selected result in the map plane: route, placed shape, start.
public struct RouteLayers: Sendable {
    public let route: [CGPoint]
    public let metrics: PolylineMetrics
    public let shape: [CGPoint]
    public let bounds: CGRect

    public init(item: RouteResultItem, plane: MapPlane) {
        route = plane.points(item.route)
        metrics = PolylineMetrics(points: route)
        shape = plane.points(item.placedShape)
        bounds = MapPlane.bounds(of: route + shape)
    }

    public var start: CGPoint? { route.first }
}

/// What the results screen shows and how: the selected result and the map camera.
@MainActor
@Observable
public final class ResultsBrowserModel {
    public private(set) var results: MatchResults?
    public private(set) var selectedRank: Int?
    public private(set) var scene: ProvinceMapScene?
    public private(set) var layers: RouteLayers?
    public private(set) var camera = MapCamera() {
        didSet { if camera != oldValue { refreshTiles() } }
    }
    public private(set) var isLoadingScene = false
    /// True when the scene could not be loaded (the map shows a message instead of a spinner).
    public private(set) var sceneFailed = false
    /// Bumped when the far-zoom rasters are ready, so the map redraws with them.
    public private(set) var rasterRevision = 0
    /// Bumped whenever a raster tile has been rendered, so the map redraws with it.
    public private(set) var tileRevision = 0
    /// Size of the map view in points, reported by the view; fits the route when it is first known.
    public var viewSize: CGSize = .zero {
        didSet {
            if needsFit, viewSize.width > 0, viewSize.height > 0 { fitRoute() }
            if viewSize != oldValue { refreshTiles() }
        }
    }
    /// Renders the raster tiles of the view (5 up to 100 m/px) in the background; cancels them when they leave the view or the province changes.
    @ObservationIgnored public let tiles: RoadTileScheduler

    /// Renders the province rasters of a scene (tests replace it to cancel the render midway).
    /// The last argument is the raster resolution (pixels per point).
    public typealias RasterRenderer = @Sendable (RoadMapIndex, CGRect, Int) async -> [RoadFarRaster]

    /// The display's backing scale (1 or 2 on a Mac), reported by the view. Tiles and province rasters are rendered at this resolution and
    /// rendered again when it changes (the window moved to another display).
    public var displayScale: Double = 1 {
        didSet {
            guard displayScale != oldValue else { return }
            refreshTiles()
            startRastersIfNeeded()
        }
    }

    /// False while the results screen is not on screen (`AppModel` sets it from the wizard step): the tile and raster renders in flight are
    /// cancelled and nothing new is started until the screen is shown again.
    public private(set) var isActive = true

    @ObservationIgnored private let cache: ProvinceCache
    @ObservationIgnored private let rasterRenderer: RasterRenderer
    @ObservationIgnored private let store: MapSceneStore
    @ObservationIgnored private var needsFit = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var rasterJob: (id: UInt64, scene: ProvinceMapScene, scale: Int, task: Task<Void, Never>)?
    @ObservationIgnored private var nextRasterJob: UInt64 = 0

    public init(cache: ProvinceCache, rasterRenderer: RasterRenderer? = nil, tileScheduler: RoadTileScheduler? = nil,
                tileBudget: RoadTileBudget = RoadTileBudget()) {
        self.cache = cache
        self.rasterRenderer = rasterRenderer ?? { index, bounds, scale in await RoadFarRaster.renderLevels(index: index, bounds: bounds, scale: scale) }
        store = MapSceneStore(tileBudget: tileBudget)
        tiles = tileScheduler ?? RoadTileScheduler()
        tiles.onTileReady = { [weak self] in self?.tileRevision += 1 }
    }

    /// Whether renders are running or queued (tiles or province rasters; tests and the debug harness).
    public var isRendering: Bool { !tiles.isIdle || rasterJob != nil }

    /// The results screen came on or off screen. Leaving cancels every tile render and the province raster render in flight (a render stopped
    /// midway installs nothing); coming back renders what the view needs again.
    public func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        refreshTiles()
        startRastersIfNeeded()
    }

    public var selectedItem: RouteResultItem? {
        results?.items.first { $0.rank == selectedRank }
    }

    /// Shows new results: selects the best one and loads the map scene of the province.
    public func show(_ newResults: MatchResults) {
        loadTask?.cancel()
        cancelRasters()
        results = newResults
        selectedRank = newResults.items.first?.rank
        scene = nil
        refreshTiles()
        layers = nil
        sceneFailed = false
        guard !newResults.items.isEmpty else { return }
        isLoadingScene = true
        let code = newResults.request.provinceCode
        let cache = cache, store = store
        loadTask = Task { [weak self] in
            guard let province = try? await cache.province(for: code) else {
                guard !Task.isCancelled else { return }
                self?.sceneLoadFailed(forCode: code)
                return
            }
            let built = await store.scene(for: province)
            guard !Task.isCancelled else { return }
            self?.sceneLoaded(built, forCode: code)
        }
    }

    public func clear() {
        loadTask?.cancel()
        cancelRasters()
        sceneFailed = false
        results = nil
        selectedRank = nil
        scene = nil
        refreshTiles()
        layers = nil
        isLoadingScene = false
    }

    public func select(rank: Int) {
        guard results?.items.contains(where: { $0.rank == rank }) == true, rank != selectedRank else { return }
        selectedRank = rank
        rebuildLayers()
        fitRoute()
    }

    /// Fits the selected route and its placed shape into the map view.
    public func fitRoute() {
        guard let layers, !layers.bounds.isNull else { return }
        guard viewSize.width > 0, viewSize.height > 0 else {
            needsFit = true
            return
        }
        needsFit = false
        camera = MapCamera.fitting(layers.bounds, in: viewSize, padding: 56)
    }

    /// Sets the camera directly (tests and the debug benchmark).
    public func setCamera(_ newCamera: MapCamera) { camera = newCamera }

    public func zoomIn() { zoomAtCenter(by: 1.6) }
    public func zoomOut() { zoomAtCenter(by: 1 / 1.6) }

    public func pan(byView delta: CGSize) { camera.pan(byView: delta) }

    public func zoom(by factor: CGFloat, around anchor: CGPoint) {
        guard viewSize.width > 0 else { return }
        camera.zoom(by: factor, around: anchor, in: viewSize)
    }

    private func zoomAtCenter(by factor: CGFloat) {
        zoom(by: factor, around: CGPoint(x: viewSize.width / 2, y: viewSize.height / 2))
    }

    private func sceneLoaded(_ built: ProvinceMapScene, forCode code: String) {
        guard results?.request.provinceCode == code else { return }
        scene = built
        isLoadingScene = false
        rebuildLayers()
        fitRoute()
        refreshTiles()
        startRastersIfNeeded()
    }

    /// The raster resolution this display needs.
    private var rasterScale: Int { RoadFarRaster.pixelScale(forDisplayScale: displayScale) }

    /// The far-zoom rasters are rendered in the background (at the display's resolution); the vector map or the tiles are used until they are ready. A
    /// cached scene already has them (no re-render per search) unless the display's scale changed since; cancelling stops the render at the next cell.
    /// Nothing runs while the results screen is not on screen.
    private func startRastersIfNeeded() {
        guard isActive, let built = scene else {
            cancelRasters()
            return
        }
        let scale = rasterScale
        if built.hasFarRasters, built.farRasterPixelScale == scale {
            cancelRasters()
            return
        }
        if let job = rasterJob, job.scene === built, job.scale == scale { return }   // already rendering exactly this
        cancelRasters()
        let render = rasterRenderer
        nextRasterJob += 1
        let id = nextRasterJob
        let task = Task { [weak self] in
            let rasters = await render(built.index, built.bounds, scale)
            let installed = !Task.isCancelled && !rasters.isEmpty
            if installed { built.setFarRasters(rasters, scale: scale) }
            self?.rasterJobEnded(id: id, installed: installed)
        }
        rasterJob = (id, built, scale, task)
    }

    private func cancelRasters() {
        rasterJob?.task.cancel()
        rasterJob = nil
    }

    /// A raster task ended. Its job is forgotten whether or not it installed anything (an empty or cancelled-from-inside render must not block
    /// a later attempt); a job that was already replaced or cancelled by the browser has another id and is left alone.
    private func rasterJobEnded(id: UInt64, installed: Bool) {
        if rasterJob?.id == id { rasterJob = nil }
        if installed { rasterRevision += 1 }
    }

    private func refreshTiles() {
        tiles.update(scene: isActive ? scene : nil, camera: camera, viewSize: viewSize, displayScale: displayScale)
    }

    private func sceneLoadFailed(forCode code: String) {
        guard results?.request.provinceCode == code else { return }   // a failure of a superseded show() is not this run's
        isLoadingScene = false
        sceneFailed = true
    }

    private func rebuildLayers() {
        guard let scene, let item = selectedItem else { layers = nil; return }
        layers = RouteLayers(item: item, plane: scene.plane)
    }
}
