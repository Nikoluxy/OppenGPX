#if DEBUG && os(macOS)
import AppKit
import SwiftUI

/// Debug-only launch arguments for taking screenshots of the app's own window (the sandboxed app
/// cannot be captured from outside without the Screen Recording permission):
///
///     -ogpx-debug-scene province|province-hover|draw-empty|draw-heart|draw-freehand|draw-invalid|error-pack|error-pack-province|error-pack-missing|progress|
///                 results-istanbul|results-istanbul-overview|results-ankara|results-kirklareli|results-bingol-bike|results-bingol-weak|results-yalova-rough|results-none|
///                 selftest|app-selftest|export-e2e|map-bench|map-coverage:<plate code, e.g. TR-34>|
///                 write-screens|text-selftest|text-e2e (DebugText.swift)
///     -ogpx-debug-appearance light|dark
///     -ogpx-debug-cores-only            (with map-coverage: only the dense city cores, not the bounding-box views)
///     -ogpx-debug-shot <file name>      (written into the app container's tmp directory; the path is printed)
///
/// Without `-ogpx-debug-scene` nothing here does anything. Everything in this folder is `#if DEBUG`: it is not compiled into Release
/// builds (`Tools/check.sh --full` verifies that).
@MainActor
enum DebugScenes {
    /// Harness output (not logging): one line on standard output for the script that launched the app.
    static func report(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static var arguments: [String] { ProcessInfo.processInfo.arguments }

    static func value(after flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    static var scene: String? { value(after: "-ogpx-debug-scene") }

    static func makeModel() -> AppModel {
        guard scene != nil else { return AppModel() }
        // Never touch the user's remembered province while taking screenshots.
        let suite = "ogpx.debug.scenes"
        UserDefaults().removePersistentDomain(forName: suite)
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        if scene == "error-pack" {
            let empty = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ogpx-empty-routing", isDirectory: true)
            try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            return AppModel(directory: empty, defaults: defaults)
        }
        if scene == "error-pack-province" || scene == "error-pack-missing" {
            // A readable manifest whose Kırklareli pack is damaged (one flipped byte: checksum mismatch) or absent.
            let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ogpx-damaged-routing", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let source = BundledProvincePackStore.defaultDirectory()
            for name in ["provinces.json", "data-version.json"] {
                try? FileManager.default.copyItem(at: source.appendingPathComponent(name), to: folder.appendingPathComponent(name))
            }
            if scene == "error-pack-province", var bytes = try? Data(contentsOf: source.appendingPathComponent("tr-39-kirklareli.ogpx")) {
                bytes[bytes.count / 2] ^= 0x55
                try? bytes.write(to: folder.appendingPathComponent("tr-39-kirklareli.ogpx"))
            }
            return AppModel(directory: folder, defaults: defaults)
        }
        return AppModel(defaults: defaults)
    }

    static func run(model: AppModel) async {
        guard let scene else { return }
        if value(after: "-ogpx-debug-appearance") == "dark" { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if value(after: "-ogpx-debug-appearance") == "light" { NSApp.appearance = NSAppearance(named: .aqua) }
        for _ in 0..<100 where model.loadState == .loading { try? await Task.sleep(for: .milliseconds(100)) }
        if scene == "selftest" {
            await selfTest(model: model)
            NSApp.terminate(nil)
            return
        }
        if scene == "app-selftest" {
            await appSelfTest(model: model)
            NSApp.terminate(nil)
            return
        }
        if scene == "write-screens" || scene == "text-selftest" || scene == "text-e2e" {
            if scene == "write-screens" { await writeScreens(model: model) }
            if scene == "text-selftest" { await textSelfTest(model: model) }
            if scene == "text-e2e" { await textEndToEnd(model: model) }
            NSApp.terminate(nil)
            return
        }
        if scene == "export-e2e" {
            await endToEnd(model: model, codes: [("TR-34", 6, .running, nil), ("TR-06", 6, .running, nil), ("TR-39", 5, .walking, nil), ("TR-12", 4, .running, nil), ("TR-12", 3, .walking, .circle), ("TR-12", 6, .walking, .heart), ("TR-12", 8, .running, .star)])
            NSApp.terminate(nil)
            return
        }
        if scene.hasPrefix("map-coverage:") {
            await mapCoverageShots(model: model, code: String(scene.dropFirst("map-coverage:".count)))
            NSApp.terminate(nil)
            return
        }
        if scene == "map-bench" {
            await mapBenchmark(model: model)
            NSApp.terminate(nil)
            return
        }
        apply(scene, to: model)
        if scene.hasPrefix("results-") || scene.hasPrefix("run:") || scene == "progress" || scene.hasPrefix("error-pack-p") || scene == "error-pack-missing" {
            await waitForRunScene(scene, model: model)
        }
        try? await Task.sleep(for: .milliseconds(scene == "progress" ? 80 : 1_200))
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .milliseconds(scene == "progress" ? 10 : 400))
        if let name = value(after: "-ogpx-debug-shot") { capture(named: name) }
        NSApp.terminate(nil)
    }

    static func startRun(_ model: AppModel, province: String, template: ShapeTemplate, activity: RoutingActivity, sizeKm: Double) {
        model.selection.select(province)
        model.go(to: .draw)
        model.drawing.applyTemplate(template)
        model.activity = activity
        model.sizeKm = sizeKm
        model.findRoutes()
    }

    /// Progress scene: capture a moment into the run; result scenes: wait for the results and the map scene.
    private static func waitForRunScene(_ scene: String, model: AppModel) async {
        if scene == "progress" {
            for _ in 0..<200 {
                if case let .matching(_, fraction) = model.run.state, fraction > 0.25 { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return
        }
        for _ in 0..<600 where model.run.state != .finished { try? await Task.sleep(for: .milliseconds(50)) }
        for _ in 0..<200 where model.browser.scene == nil && !(model.run.results?.items.isEmpty ?? true) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if scene == "results-istanbul-overview", let built = model.browser.scene {
            // The whole province in view (far zoom) once the far-zoom raster is ready.
            for _ in 0..<200 where built.farRaster(forMetersPerPixel: 300) == nil { try? await Task.sleep(for: .milliseconds(50)) }
            let size = model.browser.viewSize
            model.browser.setCamera(MapCamera.fitting(built.bounds, in: size, padding: 24))
        }
        try? await Task.sleep(for: .milliseconds(500))
    }

    private static func apply(_ scene: String, to model: AppModel) {
        switch scene {
        case "province":
            model.selection.select("TR-34")
        case "province-hover":
            model.selection.select("TR-34")
            model.selection.hoveredCode = "TR-06"
        case "draw-empty":
            model.selection.select("TR-34")
            model.go(to: .draw)
        case "draw-heart":
            model.selection.select("TR-34")
            model.go(to: .draw)
            model.drawing.applyTemplate(.heart)
            model.drawing.showsPreview = true
        case "draw-freehand":
            model.selection.select("TR-39")
            model.go(to: .draw)
            // A wobbly closed loop in two strokes, like a quick hand-drawn blob.
            let loop: [ShapePoint] = (0...140).map { index in
                let angle = 2 * Double.pi * Double(index) / 140
                let radius = 0.30 + 0.04 * sin(5 * angle)
                return ShapePoint(x: 0.5 + radius * cos(angle) * 1.1, y: 0.5 + radius * sin(angle))
            }
            model.drawing.beginStroke(at: loop[0])
            for point in loop[1..<75] { model.drawing.extendStroke(to: point) }
            model.drawing.endStroke()
            model.drawing.beginStroke(at: loop[75])
            for point in loop[76...] { model.drawing.extendStroke(to: point) }
            model.drawing.endStroke(at: loop[0])
            model.drawing.showsPreview = true
        case "draw-invalid":
            model.selection.select("TR-34")
            model.go(to: .draw)
            model.drawing.beginStroke(at: ShapePoint(x: 0.2, y: 0.2))
            model.drawing.endStroke(at: ShapePoint(x: 0.8, y: 0.7))
        case "error-pack-province", "error-pack-missing":
            startRun(model, province: "TR-39", template: .heart, activity: .running, sizeKm: 5)
        case "progress":
            startRun(model, province: "TR-34", template: .heart, activity: .running, sizeKm: 8)
        case "results-istanbul":
            startRun(model, province: "TR-34", template: .heart, activity: .running, sizeKm: 5)
        case "results-istanbul-overview":
            startRun(model, province: "TR-34", template: .heart, activity: .running, sizeKm: 5)
        case "results-ankara":
            startRun(model, province: "TR-06", template: .star, activity: .running, sizeKm: 6)
        case "results-kirklareli":
            startRun(model, province: "TR-39", template: .circle, activity: .walking, sizeKm: 4)
        case "results-bingol-bike":
            startRun(model, province: "TR-12", template: .heart, activity: .cycling, sizeKm: 10)
        case "results-yalova-rough":
            startRun(model, province: "TR-77", template: .square, activity: .running, sizeKm: 30)
        case "results-bingol-weak":
            startRun(model, province: "TR-12", template: .heart, activity: .cycling, sizeKm: 5)
        case "results-none":
            startRun(model, province: "TR-12", template: .star, activity: .cycling, sizeKm: 25)
        default:
            // "run:<plate code>:<template>:<running|walking|cycling>:<km>" starts any search (for trying combinations).
            let parts = scene.split(separator: ":").map(String.init)
            if parts.count == 5, parts[0] == "run", let template = ShapeTemplate(rawValue: parts[2]),
               let activity = RoutingActivity(rawValue: parts[3]), let km = Double(parts[4]) {
                startRun(model, province: parts[1], template: template, activity: activity, sizeKm: km)
            }
        }
    }

    /// Writes the map view only (cropped from the window), for the coverage shots.
    static func captureMap(named name: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible }), let view = window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let frame = DebugProbe.map
        let factor = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let crop = CGRect(x: frame.minX * factor, y: frame.minY * factor, width: frame.width * factor, height: frame.height * factor)
        guard let cg = bitmap.cgImage?.cropping(to: crop) else { return }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name))
    }

    static func capture(named name: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible }), let view = window.contentView else {
            report("DebugScenes: no window to capture")
            return
        }
        // Capture an active window so controls are drawn in their normal (not greyed-out) state.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        try? png.write(to: url)
        report("DebugScenes: wrote \(url.path) (\(Int(view.bounds.width))x\(Int(view.bounds.height)) pt)")
    }
}
#endif
