#if DEBUG && os(macOS)
import AppKit
import SwiftUI

/// Debug-only: drives the real window with synthetic NSEvents (no Accessibility permission needed: the events go
/// straight into this app's window) and measures the schematic map. Output lines start with `SELFTEST` / `BENCH`.
@MainActor
extension DebugScenes {
    // MARK: Synthetic input self-test

    static func selfTest(model: AppModel) async {
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            report("SELFTEST \(condition ? "PASS" : "FAIL") \(message)")
            if !condition { failures += 1 }
        }
        func info(_ message: String) { report("SELFTEST INFO \(message)") }
        guard let window = NSApp.windows.first(where: { $0.isVisible }), let content = window.contentView else {
            report("SELFTEST FAIL no window")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.acceptsMouseMovedEvents = true
        try? await Task.sleep(for: .milliseconds(600))

        func windowPoint(_ global: CGPoint) -> CGPoint { CGPoint(x: global.x, y: content.bounds.height - global.y) }
        func post(_ type: NSEvent.EventType, at global: CGPoint) {
            let event = NSEvent.mouseEvent(with: type, location: windowPoint(global), modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            if let event { NSApp.postEvent(event, atStart: false) }   // through the real event loop, so undo event groups close per event
        }
        /// A key press through the normal application path (main menu first, then the first responder).
        func key(_ characters: String, flags: NSEvent.ModifierFlags = [], keyCode: UInt16 = 0) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, characters: flags.contains(.shift) ? characters.uppercased() : characters.lowercased(),
                                                charactersIgnoringModifiers: flags.contains(.shift) ? characters.uppercased() : characters.lowercased(),
                                                isARepeat: false, keyCode: keyCode) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
        }
        func pause(_ milliseconds: Int = 250) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }
        func drag(_ points: [CGPoint]) async {
            guard let first = points.first, let last = points.last else { return }
            post(.leftMouseDown, at: first)
            for point in points.dropFirst() {
                post(.leftMouseDragged, at: point)
                await pause(8)
            }
            post(.leftMouseUp, at: last)
            await pause(300)
        }
        func findTextField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            for sub in view.subviews { if let found = findTextField(in: sub) { return found } }
            return nil
        }
        func editMenuItem(action: String) -> NSMenuItem? {
            var found: NSMenuItem?
            func walk(_ menu: NSMenu) {
                for item in menu.items {
                    if item.action.map({ NSStringFromSelector($0) }) == action { found = item }
                    if let sub = item.submenu { walk(sub) }
                }
            }
            if let menu = NSApp.mainMenu { walk(menu) }
            found?.menu?.update()
            return found
        }

        // 1. Province step: map clicks.
        let map = DebugProbe.map
        check(map.width > 100 && map.height > 100, "map frame is known (\(Int(map.width))x\(Int(map.height)))")
        guard let data = model.map else { report("SELFTEST FAIL no map data"); return }
        let viewport = MapViewport(bounds: data.bounds, size: map.size, padding: 12)
        func mapPoint(latitude: Double, longitude: Double) -> CGPoint {
            let local = viewport.viewPoint(fromMap: TurkeyMapData.project(GeoPoint(latitude: latitude, longitude: longitude)))
            return CGPoint(x: map.minX + local.x, y: map.minY + local.y)
        }
        post(.leftMouseDown, at: mapPoint(latitude: 39.93, longitude: 32.86)); post(.leftMouseUp, at: mapPoint(latitude: 39.93, longitude: 32.86))
        await pause()
        check(model.selection.selectedCode == "TR-06", "click on Ankara selects TR-06 (\(model.selection.selectedCode ?? "nil"))")
        info("hover through synthetic mouseMoved is not deliverable without the window server (covered by unit tests and screenshots)")

        // 2. The province search field keeps its own text undo; clearing it leaves nothing behind for the drawing.
        if let field = findTextField(in: content) {
            check(window.makeFirstResponder(field), "the search field takes keyboard focus")
            for character in "ank" { key(String(character)); await pause(40) }
            await pause()
            check(model.selection.query == "ank", "typing in the search field filters (query '\(model.selection.query)')")
            check(model.selection.filtered.first?.code == "TR-06", "search 'ank' finds Ankara first")
            key("z", flags: .command, keyCode: 6)
            await pause()
            check(model.selection.query != "ank", "Cmd+Z in the focused search field undoes the typing (query '\(model.selection.query)')")
            for character in "ist" { key(String(character)); await pause(40) }
            key("a", flags: .command)
            key("\u{7F}", keyCode: 51)
            await pause()
            check(model.selection.query.isEmpty && model.selection.filtered.count == 81, "select all + delete clears the search (\(model.selection.filtered.count) provinces)")
        } else {
            check(false, "the search field was found in the window")
        }
        window.makeFirstResponder(nil)
        let kirklareli = mapPoint(latitude: 41.73, longitude: 27.22)
        post(.leftMouseDown, at: kirklareli); post(.leftMouseUp, at: kirklareli)
        await pause()
        check(model.selection.selectedCode == "TR-39", "click on Kırklareli selects TR-39")
        if let name = value(after: "-ogpx-debug-shot") { capture(named: "selftest-map-" + name) }

        // 3. Draw step: two strokes, then Edit > Undo / Redo and Cmd+Z / Shift+Cmd+Z drive the drawing.
        model.next()
        await pause(600)
        let board = DebugProbe.board
        check(model.step == .draw && board.width > 100, "draw step shows the board (\(Int(board.width))x\(Int(board.height)))")
        let center = CGPoint(x: board.midX, y: board.midY)
        func circle(radius: Double) -> [CGPoint] {
            (0...48).map { index in
                let angle = 2 * Double.pi * Double(index) / 48
                return CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
            }
        }
        await drag(circle(radius: board.width * 0.32))
        check(model.drawing.strokes.count == 1 && !model.drawing.isDrawing, "first drag committed one stroke")
        let first = model.drawing.strokes.first ?? []
        let minX = first.map(\.x).min() ?? 0, maxX = first.map(\.x).max() ?? 0
        check(abs((minX + maxX) / 2 - 0.5) < 0.03 && abs((maxX - minX) - 0.64) < 0.05, String(format: "stroke stored normalised (x %.2f...%.2f)", minX, maxX))
        await drag(circle(radius: board.width * 0.12))
        check(model.drawing.strokes.count == 2, "second drag committed a second stroke (\(model.drawing.strokes.count))")
        check(model.drawing.normalizedShape != nil && model.canFindRoutes, "the drawing is valid and enables Find routes")
        if let name = value(after: "-ogpx-debug-shot") { capture(named: "selftest-draw-" + name) }

        let undoItem = editMenuItem(action: "undo:")
        info("Edit > Undo item: title '\(undoItem?.title ?? "nil")' enabled=\(undoItem?.isEnabled ?? false)")
        check(undoItem?.isEnabled == true, "Edit > Undo is enabled after drawing")
        check(undoItem?.title.contains("Çizgi ekle") == true || undoItem?.title.contains("Add Stroke") == true,
              "Edit > Undo carries the action name ('\(undoItem?.title ?? "nil")')")
        if let um = window.undoManager {
            info("undo manager: levels \(um.levelsOfUndo) groupsByEvent \(um.groupsByEvent) groupingLevel \(um.groupingLevel) canUndo \(um.canUndo) undoName '\(um.undoActionName)'")
        }
        key("z", flags: .command, keyCode: 6)
        await pause()
        check(model.drawing.strokes.count == 1, "Cmd+Z removes the last stroke (\(model.drawing.strokes.count) left)")
        let redoItem = editMenuItem(action: "redo:")
        info("Edit > Redo item: title '\(redoItem?.title ?? "nil")' enabled=\(redoItem?.isEnabled ?? false) key '\(redoItem?.keyEquivalent ?? "")' mask \(redoItem?.keyEquivalentModifierMask.rawValue ?? 0) (command \(NSEvent.ModifierFlags.command.rawValue), shift \(NSEvent.ModifierFlags.shift.rawValue))")
        check(redoItem?.isEnabled == true, "Edit > Redo is enabled after undo")
        // Shift+Cmd+Z through the real event queue and the main menu, like a key press.
        check(redoItem?.keyEquivalent == "z" && redoItem?.keyEquivalentModifierMask == [.command, .shift], "Edit > Redo is bound to Shift+Cmd+Z")
        // Which synthetic key event the main menu recognises as Shift+Cmd+Z (characters / charactersIgnoringModifiers).
        var redoVariant: String?
        for (characters, ignoring) in [("Z", "Z"), ("Z", "z"), ("z", "z"), ("z", "Z")] where model.drawing.strokes.count != 2 {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, characters: characters, charactersIgnoringModifiers: ignoring,
                                            isARepeat: false, keyCode: 6) {
                NSApp.postEvent(event, atStart: false)
            }
            await pause(400)
            if model.drawing.strokes.count == 2 { redoVariant = "characters '\(characters)', ignoring '\(ignoring)'" }
            else if model.drawing.strokes.count == 0 {
                info("variant \(characters)/\(ignoring) was taken for Undo")
                model.drawing.redo()   // back to one stroke for the next variant
                await pause()
            }
        }
        if let redoVariant { info("a synthetic Shift+Cmd+Z key event triggered Redo (\(redoVariant))") }
        else {
            info("no synthetic Shift+Cmd+Z variant triggered Redo; performing the Redo menu item instead")
            if let redoItem, let action = redoItem.action { NSApp.sendAction(action, to: redoItem.target, from: redoItem) }
            await pause()
        }
        check(model.drawing.strokes.count == 2, "Shift+Cmd+Z / Edit > Redo restores the stroke (\(model.drawing.strokes.count))")
        model.drawing.applyTemplate(.heart)
        await pause()
        let templateItem = editMenuItem(action: "undo:")
        check(templateItem?.title.contains("Şablon uygula") == true || templateItem?.title.contains("Apply Template") == true,
              "template apply registers a named undo step ('\(templateItem?.title ?? "nil")')")
        key("z", flags: .command, keyCode: 6)
        await pause()
        check(model.drawing.template == nil && model.drawing.strokes.count == 2, "Cmd+Z undoes the template and restores both strokes")
        model.drawing.applyTemplate(.heart)

        // 4. Search: progress, results, map interaction.
        model.activity = .running
        model.sizeKm = 5
        model.findRoutes()
        var fractions: [Double] = []
        var sawLoading = false
        for _ in 0..<600 {
            switch model.run.state {
            case .loadingPack: sawLoading = true
            case let .matching(_, fraction): fractions.append(fraction)
            default: break
            }
            if model.run.state == .finished { break }
            await pause(10)
        }
        check(model.run.state == .finished, "the search finishes (\(model.run.state))")
        check(fractions.isEmpty || zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 }, "progress never goes back (\(fractions.count) samples)")
        info("loading state seen: \(sawLoading); progress samples: \(fractions.count); last \(fractions.last.map { String(format: "%.2f", $0) } ?? "-")")
        guard let results = model.run.results else { check(false, "results exist"); report(failures == 0 ? "SELFTEST ALL PASSED" : "SELFTEST \(failures) FAILURE(S)"); return }
        check(!results.items.isEmpty && model.step == .results, "results are shown (\(results.items.count) routes, status \(results.status))")
        check(zip(results.items, results.items.dropFirst()).allSatisfy { $0.score >= $1.score }, "results are sorted by score")
        for _ in 0..<100 where model.browser.scene == nil { await pause(50) }
        await pause(500)
        check(model.browser.scene != nil && model.browser.layers != nil, "the map scene is ready")
        if let name = value(after: "-ogpx-debug-shot") { capture(named: "selftest-results-" + name) }

        let frame = DebugProbe.map
        let before = model.browser.camera
        let mapCenter = CGPoint(x: frame.midX, y: frame.midY)
        await drag([mapCenter, CGPoint(x: mapCenter.x + 60, y: mapCenter.y), CGPoint(x: mapCenter.x + 120, y: mapCenter.y + 30)])
        let after = model.browser.camera
        check(after.center.x < before.center.x && after.center.y < before.center.y, "dragging the map pans it (centre \(Int(before.center.x)),\(Int(before.center.y)) -> \(Int(after.center.x)),\(Int(after.center.y)))")
        model.browser.zoomIn()
        check(model.browser.camera.scale > after.scale * 1.5, "zoom in button enlarges the scale")
        model.browser.fitRoute()
        check(abs(model.browser.camera.scale - before.scale) / before.scale < 0.02, "fit route restores the fitted camera")

        // 5. Cancel goes back to the drawing, which stays intact; no late result appears.
        model.back()
        check(model.step == .draw && model.drawing.template == .heart, "back from the results keeps the drawing")
        model.selection.select("TR-34")
        model.findRoutes()
        await pause(300)
        check(model.run.isRunning, "an Istanbul search is running (\(model.run.state))")
        model.cancelSearch()
        check(model.step == .draw && model.run.state == .idle && model.drawing.template == .heart, "Cancel returns to the drawing with it intact")
        await pause(3_000)
        check(model.run.results == nil && model.run.state == .idle && model.step == .draw, "no result arrives after cancelling")

        report(failures == 0 ? "SELFTEST ALL PASSED" : "SELFTEST \(failures) FAILURE(S)")
    }

    // MARK: Map benchmark

    /// Redraw cost of the schematic map on Istanbul at several zooms: the Canvas closure (cold = cells not yet
    /// cached, warm = repeated redraws while panning) and a full-window `cacheDisplay` (all rasterisation on the CPU).
    static func mapBenchmark(model: AppModel) async {
        startRun(model, province: "TR-34", template: .heart, activity: .running, sizeKm: 5)
        for _ in 0..<600 where model.run.state != .finished { try? await Task.sleep(for: .milliseconds(50)) }
        for _ in 0..<400 where model.browser.scene == nil { try? await Task.sleep(for: .milliseconds(50)) }
        try? await Task.sleep(for: .milliseconds(800))
        guard let scene = model.browser.scene, let window = NSApp.windows.first(where: { $0.isVisible }), let view = window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            report("BENCH FAIL no scene or window")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        report("BENCH Istanbul: index build \(String(format: "%.0f", scene.buildSeconds * 1000)) ms, \(scene.index.plane.origin.latitude > 0 ? "plane ok" : "")")
        let size = DebugProbe.map.size
        report("BENCH map view \(Int(size.width))x\(Int(size.height)) pt")
        let center = scene.plane.point(GeoPoint(latitude: 41.0136, longitude: 28.9550))   // Fatih: the densest part
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        func p95(_ values: [Double]) -> Double { values.sorted()[min(values.count - 1, Int(Double(values.count) * 0.95))] }
        let milliseconds: (Double) -> String = { String(format: "%.1f", $0 * 1000) }
        let zooms = value(after: "-ogpx-debug-bench-zooms").map { $0.split(separator: ",").compactMap { Double($0) } } ?? [400.0, 200.0, 100.0, 50.0, 25.0, 12.0, 6.0, 3.0, 1.5]
        for mpp in zooms {
            let plan = scene.index.plan(visible: MapCamera(center: center, scale: CGFloat(1 / mpp)).visibleBounds(in: size), metersPerPixel: CGFloat(mpp))
            // Cold: first frame at this zoom and position.
            DebugProbe.mapDrawSeconds.removeAll()
            model.browser.setCamera(MapCamera(center: center, scale: CGFloat(1 / mpp)))
            try? await Task.sleep(for: .milliseconds(60))
            view.displayIfNeeded()
            let cold = DebugProbe.mapDrawSeconds.max() ?? -1
            // 10 up to 100 m/px: the tiles of this view render in the background; the warm phases below start with them ready (a pan then asks for new ones).
            for _ in 0..<500 where !model.browser.tiles.isIdle { try? await Task.sleep(for: .milliseconds(20)) }
            // Warm: 30 redraws with the camera moving by a few pixels (cells mostly cached).
            var closure: [Double] = [], raster: [Double] = []
            for step in 0..<30 {
                DebugProbe.mapDrawSeconds.removeAll()
                model.browser.setCamera(MapCamera(center: CGPoint(x: center.x + CGFloat(step) * 4 * CGFloat(mpp), y: center.y), scale: CGFloat(1 / mpp)))
                try? await Task.sleep(for: .milliseconds(30))
                let start = DispatchTime.now().uptimeNanoseconds
                view.cacheDisplay(in: view.bounds, to: bitmap)
                raster.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
                if let last = DebugProbe.mapDrawSeconds.last { closure.append(last) }
            }
            // Cadence: 90 display-link ticks, the camera moving 3 px per tick.
            let sampler = FrameSampler()
            DebugProbe.mapDrawStamps.removeAll()
            await sampler.run(view: view, frames: 90) { tick in
                model.browser.setCamera(MapCamera(center: CGPoint(x: center.x + CGFloat(tick) * 3 * CGFloat(mpp), y: center.y), scale: CGFloat(1 / mpp)))
            }
            let stamps = DebugProbe.mapDrawStamps
            let redrawGaps = zip(stamps.dropFirst(), stamps).map { $0 - $1 }
            report("BENCH \(mpp) m/px  Canvas redraws during 90 display refreshes: \(stamps.count)  gap median \(milliseconds(redrawGaps.isEmpty ? 0 : median(redrawGaps))) p95 \(milliseconds(redrawGaps.isEmpty ? 0 : p95(redrawGaps))) max \(milliseconds(redrawGaps.max() ?? 0)) ms")
            let cadence = sampler.intervals.isEmpty ? [0] : sampler.intervals
            report("BENCH \(mpp) m/px  display-link tick interval on the main run loop (not render-server/GPU time) median \(milliseconds(median(cadence))) p95 \(milliseconds(p95(cadence))) max \(milliseconds(cadence.max() ?? 0)) ms (60 Hz = 16.7 ms)")
            let layerNow = MapRoadLayer.make(scene: scene, camera: MapCamera(center: center, scale: CGFloat(1 / mpp)), size: size, displayScale: model.browser.displayScale)
            let drawnBy = layerNow.raster.map { "raster level \(Int($0.metersPerPixel)) m" }
                ?? (layerNow.usesTiles ? "\(layerNow.tiles.count) tiles (\(layerNow.pendingTileRects.count) pending at this moment, vector placeholder \(layerNow.plan.draws.count) cell strokes)" : "vector (\(layerNow.plan.draws.count) cell strokes)")
            report("BENCH \(mpp) m/px  display scale \(model.browser.displayScale)x, drawn by: \(drawnBy); tiles rendered so far \(model.browser.tiles.completedCount), cancelled \(model.browser.tiles.cancelledCount)")
            report("BENCH \(mpp) m/px  tiers \(plan.shownTiers.count)  edges in view \(plan.candidateEdgeCount) drawn \(plan.drawnEdgeCount)  cold \(milliseconds(cold)) ms  warm Canvas closure (records the display list only) median \(milliseconds(median(closure))) p95 \(milliseconds(p95(closure))) max \(milliseconds(closure.max() ?? 0)) ms  software window raster (cacheDisplay, CPU, upper bound) median \(milliseconds(median(raster))) p95 \(milliseconds(p95(raster))) ms")
        }
        report("BENCH cached cell sets: \(scene.index.cachedSetCount)")
    }
}

extension DebugScenes {
    /// Map-coverage screenshots of the real app for one province: the map as drawn and the reference (every edge, no LOD, no thinning,
    /// no raster) at fit-to-province and several zooms, centred and panned to the province corners, and around the dense city cores. Files:
    /// `app-<code>-<zoom>-<position>-<map|reference>.png` and `app-<code>-core-<name>-<zoom>-<map|reference>.png` in the container tmp folder.
    static func mapCoverageShots(model: AppModel, code: String) async {
        startRun(model, province: code, template: .heart, activity: .running, sizeKm: 5)
        for _ in 0..<600 where model.run.state != .finished { try? await Task.sleep(for: .milliseconds(50)) }
        report("COVERAGE \(code): search \(model.run.state), step \(model.step), browser active \(model.browser.isActive)")
        for _ in 0..<400 where model.browser.scene == nil { try? await Task.sleep(for: .milliseconds(50)) }
        guard let scene = model.browser.scene else { report("COVERAGE FAIL no scene for \(code)"); return }
        report("COVERAGE \(code): scene loaded, view \(model.browser.viewSize), display scale \(model.browser.displayScale)")
        for _ in 0..<600 where scene.farRaster(forMetersPerPixel: 300) == nil { try? await Task.sleep(for: .milliseconds(100)) }
        NSApp.activate(ignoringOtherApps: true)
        DebugProbe.hideRouteLayers = true
        defer { DebugProbe.hideRouteLayers = false; DebugProbe.referenceMode = false }
        let size = model.browser.viewSize
        let bounds = scene.bounds
        report("COVERAGE \(code): map view \(Int(size.width))x\(Int(size.height)) pt, far rasters ready: \(scene.farRaster(forMetersPerPixel: 300) != nil)")
        // `-ogpx-debug-cores-only` skips the bounding-box views (only the dense city cores are shot).
        let zooms: [(String, Double?)] = arguments.contains("-ogpx-debug-cores-only") ? []
            : [("fit", nil), ("400", 400), ("200", 200), ("100", 100), ("75", 75), ("50", 50), ("25", 25), ("12", 12), ("3", 3)]
        for (label, zoom) in zooms {
            let scale = zoom.map { CGFloat(1 / $0) } ?? MapCamera.fitting(bounds, in: size, padding: 24).scale
            let halfWidth = size.width / 2 / scale, halfHeight = size.height / 2 / scale
            var positions: [(String, CGPoint)] = [("center", CGPoint(x: bounds.midX, y: bounds.midY))]
            if zoom != nil, halfWidth * 2 < bounds.width * 1.2 {
                positions.append(("NW", CGPoint(x: bounds.minX + halfWidth, y: bounds.minY + halfHeight)))
                positions.append(("SE", CGPoint(x: bounds.maxX - halfWidth, y: bounds.maxY - halfHeight)))
            }
            for (position, center) in positions {
                await shoot(model: model, name: "app-\(code)-\(label)-\(position)", center: center, scale: scale)
            }
        }
        // Dense city cores (the views the bounding-box centre and corners never reach), at the zooms of the coverage bench plus 50 m/px.
        for core in (DenseCoreViews.istanbulAnkara + [DenseCoreViews.kirklareli]) where core.provinceCode == code {
            let center = scene.plane.point(GeoPoint(latitude: core.latitude, longitude: core.longitude))
            for zoom in (DenseCoreViews.zooms + [50]).sorted() {
                await shoot(model: model, name: "app-\(code)-core-\(core.name)-\(Int(zoom))", center: center, scale: CGFloat(1 / zoom))
            }
        }
        report("COVERAGE \(code): done")
    }

    /// Two shots of one camera: the map as the app draws it (with every tile of the view ready) and the reference (every edge, no level of detail).
    private static func shoot(model: AppModel, name: String, center: CGPoint, scale: CGFloat) async {
        for (mode, reference) in [("map", false), ("reference", true)] {
            DebugProbe.referenceMode = reference
            // An identical camera value would not trigger a redraw, so the reference view is shifted by 1 cm (invisible).
            model.browser.setCamera(MapCamera(center: CGPoint(x: center.x + (reference ? 0.01 : 0), y: center.y), scale: scale))
            for _ in 0..<600 where !model.browser.tiles.isIdle { try? await Task.sleep(for: .milliseconds(20)) }
            try? await Task.sleep(for: .milliseconds(reference ? 900 : 500))
            captureMap(named: "\(name)-\(mode).png")
        }
        DebugProbe.referenceMode = false
    }
}

/// Samples real presentation cadence: a display link ticks once per screen refresh; each tick moves the map camera,
/// so a slow redraw (the main thread busy rasterising) shows up as long intervals between ticks.
@MainActor
final class FrameSampler: NSObject {
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private(set) var intervals: [Double] = []
    private var remaining = 0
    private var step: ((Int) -> Void)?
    private var continuation: CheckedContinuation<Void, Never>?
    private var index = 0

    /// Runs `frames` ticks of the display link of `view`'s screen, calling `step(index)` on each.
    func run(view: NSView, frames: Int, step: @escaping (Int) -> Void) async {
        intervals = []
        remaining = frames
        index = 0
        last = 0
        self.step = step
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let link = view.displayLink(target: self, selector: #selector(tick(_:)))
            self.link = link
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        if last > 0 { intervals.append(link.timestamp - last) }
        last = link.timestamp
        step?(index)
        index += 1
        remaining -= 1
        if remaining <= 0 {
            link.invalidate()
            self.link = nil
            continuation?.resume()
            continuation = nil
        }
    }
}
#endif
