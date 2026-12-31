import SwiftUI

/// The local schematic map, drawn with Canvas (no MapKit): province outline, the road network in view with level of
/// detail, the placed shape (dashed), the selected route with direction arrows, and the start marker. Drag pans,
/// scroll or pinch zooms, the buttons zoom and fit the route.
struct SchematicMapView: View {
    let browser: ResultsBrowserModel
    /// The backing scale of the display the window is on (it changes when the window moves to another display): tiles and province rasters are
    /// rendered at this resolution.
    @Environment(\.displayScale) private var displayScale
    @State private var paths = RoadPathCache()
    @State private var lastTranslation: CGSize = .zero
    @State private var lastMagnification: CGFloat = 1

    var body: some View {
        // Read the observable state here so every pan, zoom or selection change redraws the canvas.
        let scene = browser.scene
        let camera = browser.camera
        let layers = browser.layers
        let rasterRevision = browser.rasterRevision   // redraw when the far-zoom rasters become available
        let tileRevision = browser.tileRevision       // ... and when a tile has been rendered
        let cache = paths
        let scale = displayScale
        GeometryReader { geometry in
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                    .fill(AppTheme.mapSea)
                Canvas { context, size in
                    _ = rasterRevision
                    _ = tileRevision
                    guard let scene else { return }
                    debugMeasureMapDraw {
                        MapDrawing.draw(in: &context, size: size, scene: scene, camera: camera, layers: layers, cache: cache, displayScale: scale)
                    }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        browser.pan(byView: CGSize(width: value.translation.width - lastTranslation.width,
                                                   height: value.translation.height - lastTranslation.height))
                        lastTranslation = value.translation
                    }
                    .onEnded { _ in lastTranslation = .zero })
                .simultaneousGesture(MagnifyGesture()
                    .onChanged { value in
                        browser.zoom(by: value.magnification / lastMagnification, around: value.startLocation)
                        lastMagnification = value.magnification
                    }
                    .onEnded { _ in lastMagnification = 1 })
                #if os(macOS)
                .overlay {
                    ScrollZoomCatcher { deltaY, location, precise in
                        browser.zoom(by: exp(deltaY * (precise ? 0.01 : 0.12)), around: location)
                    }
                }
                #endif
                if scene == nil {
                    if browser.sceneFailed {
                        Label("map.unavailable", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(AppTheme.warning)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ProgressView {
                            Text("map.loading").foregroundStyle(AppTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                controls
                    .padding(10)
                Text("map.attribution")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.regularMaterial, in: Capsule())
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
            .onChange(of: geometry.size, initial: true) { browser.viewSize = geometry.size }
            .onChange(of: displayScale, initial: true) { browser.displayScale = displayScale }
        }
        .debugProbeMap()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("map.a11y"))
    }

    private var controls: some View {
        VStack(spacing: 6) {
            mapButton("plus", "map.zoomIn") { browser.zoomIn() }
            mapButton("minus", "map.zoomOut") { browser.zoomOut() }
            mapButton("scope", "map.fit") { browser.fitRoute() }
        }
        .padding(5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: AppTheme.Radius.control + 2, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
    }

    private func mapButton(_ symbol: String, _ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.bordered)
        .help(Text(title))
        .accessibilityLabel(Text(title))
    }
}

/// The drawing of all map layers for one camera.
enum MapDrawing {
    static func draw(in context: inout GraphicsContext, size: CGSize, scene: ProvinceMapScene, camera: MapCamera,
                     layers: RouteLayers?, cache: RoadPathCache, displayScale: CGFloat) {
        let scale = camera.scale
        let screen = context
        // Everything in map-plane metres below: translate/scale once, widths are divided by the scale.
        context.translateBy(x: size.width / 2 - camera.center.x * scale, y: size.height / 2 - camera.center.y * scale)
        context.scaleBy(x: scale, y: scale)
        let pixel = 1 / scale

        let outline = cache.outlinePath(for: scene)
        context.fill(outline, with: .color(AppTheme.mapLand), style: FillStyle(eoFill: true))

        // Roads: below 5 m/px vector strokes (the display geometry, every tier, nothing thinned); 5 up to 100 m/px raster tiles (the vector map
        // shows only where a tile is still rendering); from 100 m/px the pre-rendered province raster. Every tier is the road ink at the tier's
        // opacity (`MapRoadStyle`).
        #if DEBUG
        if DebugProbe.referenceMode {
            // Reference rendering for the coverage comparison: every edge, full geometry, one style; no level of detail,
            // thinning, fill, tile or raster.
            let everything = scene.index.plan(visible: camera.visibleBounds(in: size), metersPerPixel: 1,
                                              budget: [Int.max, Int.max, Int.max, Int.max])
            for draw in everything.draws {
                context.stroke(cache.path(for: draw, province: scene.provinceCode, index: scene.index), with: .color(AppTheme.mapRoad(.major)),
                               style: StrokeStyle(lineWidth: 1 * pixel, lineCap: .butt, lineJoin: .bevel))
            }
            return
        }
        #endif
        let layer = MapRoadLayer.make(scene: scene, camera: camera, size: size, displayScale: Double(displayScale))
        let lineCap: CGLineCap = .butt
        let lineJoin: CGLineJoin = .bevel
        let plan = layer.plan
        // The pre-rendered masks (province raster, tiles) are alpha-only images tinted with the road ink.
        if let raster = layer.raster {
            var image = context.resolve(Image(decorative: raster.image, scale: 1).renderingMode(.template).interpolation(.high))
            image.shading = .color(AppTheme.mapRoadInk)
            context.draw(image, in: raster.bounds)
        }
        // Tiles are drawn in screen space with their edges snapped to device pixels: neighbouring tiles then share an exact edge, whereas a
        // tile placed at a fractional position blends its border pixels with nothing and leaves a light hairline between tiles.
        let deviceScale = max(displayScale, 1)
        func snapped(_ value: CGFloat) -> CGFloat { (value * deviceScale).rounded() / deviceScale }
        for tile in layer.tiles {
            let first = camera.viewPoint(CGPoint(x: tile.rect.minX, y: tile.rect.minY), in: size)
            let last = camera.viewPoint(CGPoint(x: tile.rect.maxX, y: tile.rect.maxY), in: size)
            let target = CGRect(x: snapped(first.x), y: snapped(first.y), width: snapped(last.x) - snapped(first.x), height: snapped(last.y) - snapped(first.y))
            var image = screen.resolve(Image(decorative: tile.image, scale: 1).renderingMode(.template).interpolation(.high))
            image.shading = .color(AppTheme.mapRoadInk)
            screen.draw(image, in: target)
        }
        if layer.raster == nil, !plan.draws.isEmpty {
            // The vector map: the whole view below 5 m/px; at 5 up to 100 m/px only the placeholder for tiles that are not ready.
            var vector = context
            if layer.usesTiles {
                var pending = Path()
                for rect in layer.pendingTileRects { pending.addRect(rect) }
                vector.clip(to: pending)
            }
            let detailBoost = MapRoadStyle.detailBoost(metersPerPixel: camera.metersPerPixel)
            for tier in RoadTier.allCases.reversed() {
                let color = AppTheme.mapRoad(tier)
                let style = StrokeStyle(lineWidth: MapRoadStyle.lineWidth(of: tier) * detailBoost * pixel, lineCap: lineCap, lineJoin: lineJoin)
                for draw in plan.draws where draw.tier == tier {
                    vector.stroke(cache.path(for: draw, province: scene.provinceCode, index: scene.index), with: .color(color), style: style)
                }
            }
        }
        context.stroke(outline, with: .color(AppTheme.mapBoundary), lineWidth: 1.6 * pixel)

        #if DEBUG
        if DebugProbe.hideRouteLayers { return }
        #endif
        guard let layers else { return }
        if layers.shape.count >= 2 {
            var shape = Path()
            shape.addLines(layers.shape)
            context.stroke(shape, with: .color(AppTheme.previewInk),
                           style: StrokeStyle(lineWidth: 2.2 * pixel, lineCap: .round, lineJoin: .round, dash: [7 * pixel, 6 * pixel]))
        }
        if layers.route.count >= 2 {
            var route = Path()
            route.addLines(layers.route)
            context.stroke(route, with: .color(AppTheme.routeCasing),
                           style: StrokeStyle(lineWidth: 9 * pixel, lineCap: .round, lineJoin: .round))
            context.stroke(route, with: .color(AppTheme.routeInk),
                           style: StrokeStyle(lineWidth: 5.5 * pixel, lineCap: .round, lineJoin: .round))
        }

        // Direction arrows and the start marker are drawn in screen space so they keep their size.
        let overlay = screen
        let spacing = 130 * Double(pixel)
        for distance in layers.metrics.arrowDistances(spacing: spacing) {
            guard let sample = layers.metrics.sample(at: distance) else { continue }
            let at = camera.viewPoint(sample.point, in: size)
            guard at.x > -20, at.y > -20, at.x < size.width + 20, at.y < size.height + 20 else { continue }
            var arrow = Path()
            arrow.move(to: CGPoint(x: 5, y: 0))
            arrow.addLine(to: CGPoint(x: -4, y: -4.5))
            arrow.addLine(to: CGPoint(x: -1.5, y: 0))
            arrow.addLine(to: CGPoint(x: -4, y: 4.5))
            arrow.closeSubpath()
            let transform = CGAffineTransform(translationX: at.x, y: at.y).rotated(by: sample.heading)
            overlay.fill(arrow.applying(transform), with: .color(AppTheme.routeCasing))
        }
        if let start = layers.start {
            let at = camera.viewPoint(start, in: size)
            let ring = CGRect(x: at.x - 8, y: at.y - 8, width: 16, height: 16)
            overlay.fill(Path(ellipseIn: ring), with: .color(AppTheme.routeCasing))
            overlay.fill(Path(ellipseIn: ring.insetBy(dx: 2.5, dy: 2.5)), with: .color(AppTheme.routeStart))
        }
    }
}
